//! Bump arena over one fixed-capacity block (SPEC section 3).
//!
//! Only `create` takes a `std.mem.Allocator`; `deinit` uses the one stored
//! by `create`. Every other operation works inside the block it already owns
//! and never calls an allocator (SPEC guarantee 5.1). The counting-allocator
//! test in tests/spec_checks.zig checks this at run time.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Errors of `Arena.create`.
pub const CreateError = error{ InvalidArgument, OutOfMemory };

/// Errors of `Arena.alloc`.
pub const AllocError = error{ InvalidArgument, Full };

/// Largest alignment `alloc` accepts (SPEC section 3.2).
pub const max_alignment = 16;

/// Alignment of the block start. At least 16 (SPEC section 3.1).
pub const block_alignment: std.mem.Alignment = .@"16";

pub const Arena = struct {
    /// Allocator that owns the block. Used only by `create` and `deinit`.
    gpa: Allocator,
    /// The block. `null` after `deinit`; every operation asserts it is not null.
    block: ?[]align(block_alignment.toByteUnits()) u8,
    /// Number of bytes consumed so far (SPEC `used`).
    cursor: usize,

    /// Obtains one block of `capacity_bytes` bytes from `gpa`.
    /// The block contents are undefined. Release it with `deinit`.
    ///
    /// The block is requested with `rawAlloc` and never written here. The
    /// `alignedAlloc` of `std.mem.Allocator` would fill it with undefined bytes
    /// in Debug and ReleaseSafe, which makes every page resident at creation;
    /// with `rawAlloc`, an allocator that maps pages on first use (as
    /// `std.heap.page_allocator` does on Linux) backs only the pages the
    /// arena hands out.
    pub fn create(gpa: Allocator, capacity_bytes: usize) CreateError!Arena {
        if (capacity_bytes == 0) return error.InvalidArgument;
        const ptr = gpa.rawAlloc(capacity_bytes, block_alignment, @returnAddress()) orelse
            return error.OutOfMemory;
        const block: []align(block_alignment.toByteUnits()) u8 = @alignCast(ptr[0..capacity_bytes]);
        return .{ .gpa = gpa, .block = block, .cursor = 0 };
    }

    /// Releases the block. A second call, or any use of the arena after this
    /// call, panics with a message that starts with "terasering:" in every
    /// build mode.
    ///
    /// The block goes back with `rawFree`, unwritten, for the same reason as
    /// in `create`: `free` would first fill all of it with undefined bytes.
    pub fn deinit(self: *Arena) void {
        const block = self.block orelse @panic("terasering: double release of Arena");
        self.gpa.rawFree(block, block_alignment, @returnAddress());
        self.block = null;
        self.cursor = 0;
    }

    /// Reserves `size` bytes aligned to `alignment` and returns their offset
    /// from the block start. The memory is not initialized.
    ///
    /// `size` must be greater than 0. `alignment` must be a power of two from
    /// 1 to 16. Fails with `Full` when the request does not fit; a failed call
    /// changes nothing.
    pub fn alloc(self: *Arena, size: usize, alignment: usize) AllocError!usize {
        const block = self.live();
        if (size == 0) return error.InvalidArgument;
        if (!isValidAlignment(alignment)) return error.InvalidArgument;
        const start = try bump(self.cursor, size, alignment, block.len);
        self.cursor = start + size;
        return start;
    }

    /// Makes the whole block available again. Every offset returned before
    /// is invalid afterwards; this is not detected (SPEC section 5).
    pub fn reset(self: *Arena) void {
        _ = self.live();
        self.cursor = 0;
    }

    /// Number of bytes consumed so far, including alignment padding.
    pub fn used(self: *const Arena) usize {
        _ = self.live();
        return self.cursor;
    }

    /// The capacity given to `create`.
    pub fn capacity(self: *const Arena) usize {
        return self.live().len;
    }

    /// Convenience outside the SPEC (section 6): the `len` bytes at `offset`.
    /// Asserts that the range lies inside the consumed part of the block.
    pub fn bytes(self: *const Arena, offset: usize, len: usize) []u8 {
        const block = self.live();
        const end = std.math.add(usize, offset, len) catch
            @panic("terasering: Arena.bytes range overflows");
        if (end > self.cursor) @panic("terasering: Arena.bytes range is outside the used part");
        return block[offset..end];
    }

    fn live(self: *const Arena) []align(block_alignment.toByteUnits()) u8 {
        return self.block orelse @panic("terasering: use of Arena after release");
    }

    /// Convenience layer outside the SPEC (section 6): the arena as a
    /// `std.mem.Allocator`, so standard containers can use it.
    ///
    /// - `alloc` with an alignment from 1 to 16 is the SPEC `alloc`. An
    ///   alignment above 16, which the SPEC `alloc` refuses (SPEC section 8
    ///   item 2), is served by aligning the address instead of the offset:
    ///   the padding comes from the block and counts in `used`. A request
    ///   that does not fit fails as `error.OutOfMemory`, like `Full`.
    /// - `free` reclaims the bytes only when they are the last allocation;
    ///   otherwise it does nothing. `reset` reclaims everything.
    /// - `resize` grows or shrinks the last allocation in place, and shrinks
    ///   any other allocation without reclaiming its tail. `remap` never moves.
    ///
    /// Every slice obtained through this allocator is invalid after `reset`
    /// or `deinit`; this is not detected (SPEC section 5).
    pub fn allocator(self: *Arena) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{
        .alloc = vtableAlloc,
        .resize = vtableResize,
        .remap = vtableRemap,
        .free = vtableFree,
    };

    fn fromContext(ctx: *anyopaque) *Arena {
        // `ctx` is the `*Arena` stored by `allocator()`.
        return @ptrCast(@alignCast(ctx));
    }

    /// Offset of `memory` in the block. Panics when `memory` does not lie
    /// inside the used part of the block. This catches a slice from another
    /// allocator, and a slice from before a `reset` only while the cursor has
    /// not moved past it again. It does not detect every stale slice.
    fn offsetOf(self: *const Arena, memory: []u8) usize {
        const block = self.live();
        const start = @intFromPtr(memory.ptr) -% @intFromPtr(block.ptr);
        if (start > self.cursor or memory.len > self.cursor - start) {
            @panic("terasering: memory passed to Arena.allocator() is not a live allocation of this arena");
        }
        return start;
    }

    fn isLast(self: *const Arena, start: usize, len: usize) bool {
        return start + len == self.cursor;
    }

    fn vtableAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self = fromContext(ctx);
        const a = alignment.toByteUnits();
        if (a <= max_alignment) {
            const offset = self.alloc(len, a) catch return null;
            return self.live().ptr + offset;
        }
        // The block start is aligned to 16 only, so an aligned offset is not
        // an aligned address here. Bump on addresses instead. Neither sum can
        // overflow: `base + block.len` is the end of a real allocation.
        const block = self.live();
        if (len == 0) return null;
        const base = @intFromPtr(block.ptr);
        const addr = bump(base + self.cursor, len, a, base + block.len) catch return null;
        const start = addr - base;
        self.cursor = start + len;
        return block.ptr + start;
    }

    fn vtableResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = alignment;
        _ = ret_addr;
        const self = fromContext(ctx);
        const start = self.offsetOf(memory);
        if (!self.isLast(start, memory.len)) return new_len <= memory.len;
        const end = std.math.add(usize, start, new_len) catch return false;
        if (end > self.live().len) return false;
        self.cursor = end;
        return true;
    }

    fn vtableRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (vtableResize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn vtableFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;
        const self = fromContext(ctx);
        const start = self.offsetOf(memory);
        if (self.isLast(start, memory.len)) self.cursor = start;
    }
};

/// True when `alignment` is a power of two from 1 to `max_alignment`.
pub fn isValidAlignment(alignment: usize) bool {
    return alignment != 0 and alignment <= max_alignment and (alignment & (alignment - 1)) == 0;
}

/// The SPEC 3.2 algorithm as a pure function. Returns the start offset of a
/// request of `size` bytes at `alignment`, with the cursor at `cursor`, in a
/// block of `capacity_bytes`. Any overflow is `Full`.
/// Assumes `alignment` is a power of two.
pub fn bump(cursor: usize, size: usize, alignment: usize, capacity_bytes: usize) error{Full}!usize {
    const mask = alignment - 1;
    const start = (std.math.add(usize, cursor, mask) catch return error.Full) & ~mask;
    const end = std.math.add(usize, start, size) catch return error.Full;
    if (end > capacity_bytes) return error.Full;
    return start;
}

const testing = std.testing;

test "3.1 create: capacity 0 is InvalidArgument and requests no memory" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    try testing.expectError(error.InvalidArgument, Arena.create(failing.allocator(), 0));
    try testing.expectEqual(0, failing.allocations);
}

test "3.1 create: an allocator that fails gives OutOfMemory" {
    try testing.expectError(error.OutOfMemory, Arena.create(testing.failing_allocator, 64));
}

test "3.1 create: every allocation failure point is reported and leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var arena: Arena = try .create(gpa, 128);
            defer arena.deinit();
        }
    }.run, .{});
}

test "3.1 create: block start aligned to 16, used 0, one allocation" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    var arena: Arena = try .create(failing.allocator(), 3);
    defer arena.deinit();
    try testing.expect(std.mem.isAligned(@intFromPtr(arena.block.?.ptr), 16));
    try testing.expectEqual(0, arena.used());
    try testing.expectEqual(3, arena.capacity());
    try testing.expectEqual(1, failing.allocations);
}

test "3.2 alloc: size 0 is InvalidArgument" {
    var arena: Arena = try .create(testing.allocator, 32);
    defer arena.deinit();
    try testing.expectError(error.InvalidArgument, arena.alloc(0, 1));
    try testing.expectEqual(0, arena.used());
}

test "3.2 alloc: only powers of two from 1 to 16 are valid alignments" {
    var arena: Arena = try .create(testing.allocator, 256);
    defer arena.deinit();
    for ([_]usize{ 0, 3, 5, 6, 7, 12, 17, 24, 32, 64, std.math.maxInt(usize) }) |a| {
        try testing.expectError(error.InvalidArgument, arena.alloc(1, a));
    }
    try testing.expectEqual(0, arena.used());
    for ([_]usize{ 1, 2, 4, 8, 16 }) |a| {
        const offset = try arena.alloc(1, a);
        try testing.expect(std.mem.isAligned(offset, a));
    }
}

test "3.2 alloc: an invalid argument is reported even when the arena is full" {
    var arena: Arena = try .create(testing.allocator, 8);
    defer arena.deinit();
    try testing.expectEqual(0, try arena.alloc(8, 1));
    try testing.expectError(error.Full, arena.alloc(1, 1));
    try testing.expectError(error.InvalidArgument, arena.alloc(0, 1));
    try testing.expectError(error.InvalidArgument, arena.alloc(1, 3));
}

test "3.2 alloc: algorithm start = alignUp(used, align), used = start + size" {
    var arena: Arena = try .create(testing.allocator, 64);
    defer arena.deinit();
    try testing.expectEqual(0, try arena.alloc(1, 1));
    try testing.expectEqual(8, try arena.alloc(8, 8));
    try testing.expectEqual(16, try arena.alloc(4, 4));
    try testing.expectEqual(20, arena.used());
    try testing.expectEqual(32, try arena.alloc(1, 16));
    try testing.expectEqual(33, arena.used());
}

test "3.2 alloc: a failed allocation leaves used unchanged" {
    var arena: Arena = try .create(testing.allocator, 16);
    defer arena.deinit();
    _ = try arena.alloc(1, 1);
    try testing.expectError(error.Full, arena.alloc(8, 16));
    try testing.expectError(error.Full, arena.alloc(std.math.maxInt(usize), 1));
    try testing.expectError(error.Full, arena.alloc(std.math.maxInt(usize), 16));
    try testing.expectEqual(1, arena.used());
    try testing.expectEqual(1, try arena.alloc(15, 1));
    try testing.expectEqual(16, arena.used());
}

test "3.2 alloc: arithmetic overflow is Full" {
    const max = std.math.maxInt(usize);
    try testing.expectError(error.Full, bump(max, 1, 1, max));
    try testing.expectError(error.Full, bump(max - 3, 1, 16, max));
    try testing.expectError(error.Full, bump(16, max, 1, max));
    try testing.expectError(error.Full, bump(max - 1, 2, 1, max));
    try testing.expectEqual(max - 1, try bump(max - 1, 1, 1, max));
}

test "3.2 alloc: aligned offsets are aligned addresses and allocations do not overlap" {
    var arena: Arena = try .create(testing.allocator, 512);
    defer arena.deinit();
    const Range = struct { offset: usize, len: usize };
    var ranges: [512]Range = undefined;
    var n: usize = 0;
    const alignments = [_]usize{ 1, 2, 4, 8, 16 };
    var i: usize = 0;
    while (true) : (i += 1) {
        const a = alignments[i % alignments.len];
        const size = 1 + i % 7;
        const offset = arena.alloc(size, a) catch |err| switch (err) {
            error.Full => break,
            error.InvalidArgument => return err,
        };
        const slice = arena.bytes(offset, size);
        try testing.expect(std.mem.isAligned(@intFromPtr(slice.ptr), a));
        @memset(slice, @truncate(n));
        ranges[n] = .{ .offset = offset, .len = size };
        n += 1;
    }
    try testing.expect(n > 10);
    for (ranges[0..n], 0..) |r, k| {
        for (arena.bytes(r.offset, r.len)) |b| try testing.expectEqual(@as(u8, @truncate(k)), b);
    }
}

test "3.3 reset: used becomes 0 and the block is kept" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    var arena: Arena = try .create(failing.allocator(), 32);
    defer arena.deinit();
    const ptr = arena.block.?.ptr;
    try testing.expectEqual(0, try arena.alloc(32, 1));
    try testing.expectError(error.Full, arena.alloc(1, 1));
    arena.reset();
    try testing.expectEqual(0, arena.used());
    try testing.expectEqual(ptr, arena.block.?.ptr);
    try testing.expectEqual(0, try arena.alloc(32, 1));
    try testing.expectEqual(1, failing.allocations);
    try testing.expectEqual(0, failing.deallocations);
}

test "3.4 queries: used and capacity" {
    var arena: Arena = try .create(testing.allocator, 100);
    defer arena.deinit();
    try testing.expectEqual(100, arena.capacity());
    _ = try arena.alloc(10, 1);
    try testing.expectEqual(10, arena.used());
    try testing.expectEqual(100, arena.capacity());
}

test "3.5 release: deinit frees the block exactly once" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    var arena: Arena = try .create(failing.allocator(), 16);
    arena.deinit();
    try testing.expectEqual(null, arena.block);
    try testing.expectEqual(1, failing.deallocations);
}

test "3.1 create and 3.5 release do not write to the block" {
    // The block contents are undefined (SPEC 3.1), so `create` and `deinit`
    // have no reason to touch them. Writing them would make every page of the
    // block resident at creation, whatever the caller uses.
    var buffer: [256]u8 align(16) = undefined;
    @memset(&buffer, 0x5a);
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var arena: Arena = try .create(fixed.allocator(), 128);
    for (arena.live()) |b| try testing.expectEqual(0x5a, b);
    arena.deinit();
    for (buffer) |b| try testing.expectEqual(0x5a, b);
}

test "3.1 create: on Linux an untouched block is not resident" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const page = std.heap.pageSize();
    const capacity_bytes = 16 * 1024 * 1024;
    var arena: Arena = try .create(std.heap.page_allocator, capacity_bytes);
    defer arena.deinit();
    const block = arena.live();
    var vec: [capacity_bytes / 4096]u8 = undefined;
    const pages = std.math.divCeil(usize, block.len, page) catch unreachable;
    try testing.expect(pages <= vec.len);
    const base = std.mem.alignBackward(usize, @intFromPtr(block.ptr), page);
    const rc = std.os.linux.mincore(@ptrFromInt(base), pages * page, &vec);
    try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(rc));
    var resident: usize = 0;
    for (vec[0..pages]) |v| resident += v & 1;
    try testing.expectEqual(0, resident);
}

test "allocator(): meets the std.mem.Allocator contract (std.heap.testAllocator)" {
    var arena: Arena = try .create(testing.allocator, 1 << 20);
    defer arena.deinit();
    try std.heap.testAllocator(arena.allocator());
    arena.reset();
    try std.heap.testAllocatorAlignedShrink(arena.allocator());
}

test "allocator(): every alignment from 1 to 16 under the validation wrapper" {
    var arena: Arena = try .create(testing.allocator, 4096);
    defer arena.deinit();
    var validation = std.mem.validationWrap(arena.allocator());
    const a = validation.allocator();
    inline for (.{ .@"1", .@"2", .@"4", .@"8", .@"16" }) |alignment| {
        const s = try a.alignedAlloc(u8, alignment, 3);
        try testing.expect(std.mem.isAligned(@intFromPtr(s.ptr), comptime std.mem.Alignment.toByteUnits(alignment)));
        a.free(s);
    }
}

test "allocator(): meets the contract for alignments up to 64 (std.heap.testAllocatorAligned)" {
    var arena: Arena = try .create(testing.allocator, 1 << 20);
    defer arena.deinit();
    try std.heap.testAllocatorAligned(arena.allocator());
}

test "allocator(): alignment above 16 aligns the address and counts the padding" {
    var arena: Arena = try .create(testing.allocator, 1 << 16);
    defer arena.deinit();
    var validation = std.mem.validationWrap(arena.allocator());
    const a = validation.allocator();
    _ = try a.alloc(u8, 1);
    inline for (.{ 32, 64, 4096 }) |n| {
        const before = arena.used();
        const s = try a.alignedAlloc(u8, comptime .fromByteUnits(n), 3);
        const start = @intFromPtr(s.ptr) - @intFromPtr(arena.live().ptr);
        try testing.expect(std.mem.isAligned(@intFromPtr(s.ptr), n));
        try testing.expect(start >= before);
        try testing.expectEqual(start + 3, arena.used());
    }
    // The SPEC `alloc` still refuses alignment above 16.
    try testing.expectError(error.InvalidArgument, arena.alloc(1, 32));
}

test "allocator(): alignment above 16 holds when the block start is aligned to 16 only" {
    // A block 16 bytes past a 4096 boundary: an aligned offset is then not an
    // aligned address for any alignment above 16.
    var buffer: [8192]u8 align(4096) = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(buffer[16..]);
    var arena: Arena = try .create(fixed.allocator(), 4096);
    defer arena.deinit();
    try testing.expectEqual(16, @intFromPtr(arena.live().ptr) % 4096);
    const a = arena.allocator();
    inline for (.{ 32, 64, 2048 }) |n| {
        const s = try a.alignedAlloc(u8, comptime .fromByteUnits(n), 1);
        try testing.expect(std.mem.isAligned(@intFromPtr(s.ptr), n));
    }
}

test "allocator(): a request that does not fit is OutOfMemory and changes nothing" {
    var arena: Arena = try .create(testing.allocator, 64);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try a.alloc(u8, 1);
    // 64 bytes cannot fit after the first byte, wherever the block starts.
    try testing.expectError(error.OutOfMemory, a.alloc(u8, 64));
    try testing.expectError(error.OutOfMemory, a.alignedAlloc(u8, comptime .fromByteUnits(32), 64));
    try testing.expectEqual(1, arena.used());
}

test "allocator(): free reclaims only the last allocation" {
    var arena: Arena = try .create(testing.allocator, 64);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try a.alloc(u8, 8);
    const second = try a.alloc(u8, 8);
    try testing.expectEqual(16, arena.used());
    a.free(first);
    try testing.expectEqual(16, arena.used());
    a.free(second);
    try testing.expectEqual(8, arena.used());
}

test "allocator(): resize grows the last allocation in place and refuses others" {
    var arena: Arena = try .create(testing.allocator, 64);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try a.alloc(u8, 8);
    try testing.expect(a.resize(first, 32));
    try testing.expectEqual(32, arena.used());
    const grown = first.ptr[0..32];
    const second = try a.alloc(u8, 8);
    try testing.expect(!a.resize(grown, 40));
    try testing.expect(a.resize(grown, 16));
    try testing.expectEqual(40, arena.used());
    try testing.expect(!a.resize(second, 64));
    try testing.expectEqual(null, a.remap(second, 64));
}

test "allocator(): a standard container on the arena, released by reset" {
    var arena: Arena = try .create(testing.allocator, 4096);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..3) |_| {
        var list: std.ArrayList(u32) = .empty;
        for (0..100) |i| try list.append(a, @intCast(i));
        try testing.expectEqual(4950, sum: {
            var s: u32 = 0;
            for (list.items) |x| s += x;
            break :sum s;
        });
        arena.reset();
    }
}
