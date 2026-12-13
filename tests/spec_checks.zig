//! Checks that SPEC section 7 requires beyond the vectors:
//! the generation wrap rule (item 4) and guarantee 5.1 (item 3).

const std = @import("std");
const terasering = @import("terasering");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Arena = terasering.Arena;
const Handle = terasering.Handle;
const testing = std.testing;

// SPEC 7.4: generation wrap

test "7.4 wrap: free of a slot at generation 4294967295 wraps to 0" {
    var pool: terasering.Pool(i32) = try .create(testing.allocator, 2);
    defer pool.deinit();
    pool.setGenerationForTest(0, std.math.maxInt(u32));
    const last = try pool.allocate(1);
    try testing.expectEqual(Handle{ .index = 0, .generation = 4294967295 }, last);
    try pool.free(last);
    const wrapped = try pool.allocate(2);
    try testing.expectEqual(Handle{ .index = 0, .generation = 0 }, wrapped);
    try testing.expectError(error.Stale, pool.get(last));
    try testing.expectEqual(2, try pool.get(wrapped));
}

test "7.4 wrap: reset of an occupied slot at generation 4294967295 wraps to 0" {
    var pool: terasering.Pool(i32) = try .create(testing.allocator, 2);
    defer pool.deinit();
    pool.setGenerationForTest(0, std.math.maxInt(u32));
    pool.setGenerationForTest(1, std.math.maxInt(u32) - 1);
    const a = try pool.allocate(1);
    try testing.expectEqual(4294967295, a.generation);
    pool.reset();
    try testing.expectEqual(Handle{ .index = 0, .generation = 0 }, try pool.allocate(0));
    // Slot 1 was free during the reset, so its generation did not move.
    try testing.expectEqual(Handle{ .index = 1, .generation = 4294967294 }, try pool.allocate(0));
}

test "4.5 documented limit: after a wrap an old handle names the new value" {
    // This is the one case where a handle refers to a value it was not issued
    // for. It needs 4294967296 frees of a single slot; the test-only setter
    // stands in for 4294967295 of them.
    var pool: terasering.Pool(i32) = try .create(testing.allocator, 1);
    defer pool.deinit();
    const old = try pool.allocate(10);
    try pool.free(old); // generation 1
    pool.setGenerationForTest(0, std.math.maxInt(u32)); // as if 4294967294 more frees ran
    try pool.free(try pool.allocate(11)); // wraps to 0
    const new = try pool.allocate(12);
    try testing.expectEqual(old, new);
    try testing.expectEqual(12, try pool.get(old));
}

// SPEC 5.1: no allocation after creation

/// Counts every call into the vtable of a child allocator.
const CountingAllocator = struct {
    child: Allocator,
    allocs: usize = 0,
    resizes: usize = 0,
    remaps: usize = 0,
    frees: usize = 0,

    fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn total(self: CountingAllocator) usize {
        return self.allocs + self.resizes + self.remaps + self.frees;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        // `ctx` is the `*CountingAllocator` stored by `allocator()`.
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.resizes += 1;
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.remaps += 1;
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.frees += 1;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

const HotLoopResult = struct { counts: CountingAllocator, checksum: u64 };

/// Creates one arena and one pool, then runs every hot-path operation
/// `iterations` times. Any error ends the run, so only the success path is
/// measured; the checksum confirms the values each operation returned.
fn hotLoop(iterations: u64) !HotLoopResult {
    var counting: CountingAllocator = .{ .child = testing.allocator };
    const gpa = counting.allocator();
    var checksum: u64 = 0;
    {
        var arena: Arena = try .create(gpa, 256);
        defer arena.deinit();
        var pool: terasering.Pool(u64) = try .create(gpa, 8);
        defer pool.deinit();

        var i: u64 = 0;
        while (i < iterations) : (i += 1) {
            const offset = try arena.alloc(24, 8); // 0
            const second = try arena.alloc(1, 16); // 32
            checksum +%= offset + second + arena.used(); // 0 + 32 + 33
            arena.reset();

            const h = try pool.allocate(i);
            try pool.set(h, i * 2);
            checksum +%= try pool.get(h); // 2i
            checksum +%= pool.count(); // 1
            try pool.free(h);
            if (i % 1024 == 0) pool.reset();
        }
    }
    return .{ .counts = counting, .checksum = checksum };
}

/// Expected checksum: 65 from the arena, 1 from count, 2i from get.
fn expectedChecksum(n: u64) u64 {
    return 66 * n +% n * (n -% 1);
}

test "5.1: 100000 iterations allocate exactly as often as 1 iteration" {
    const one = try hotLoop(1);
    const many = try hotLoop(100_000);

    try testing.expectEqual(expectedChecksum(1), one.checksum);
    try testing.expectEqual(expectedChecksum(100_000), many.checksum);

    try testing.expectEqual(one.counts.allocs, many.counts.allocs);
    try testing.expectEqual(one.counts.resizes, many.counts.resizes);
    try testing.expectEqual(one.counts.remaps, many.counts.remaps);
    try testing.expectEqual(one.counts.frees, many.counts.frees);

    // Measured constants: one block per arena and pool, each freed once.
    try testing.expectEqual(2, many.counts.allocs);
    try testing.expectEqual(2, many.counts.frees);
    try testing.expectEqual(4, many.counts.total());
}

/// True when no parameter of `f` is a `std.mem.Allocator`.
fn takesNoAllocator(comptime f: anytype) bool {
    for (@typeInfo(@TypeOf(f)).@"fn".param_types) |P| {
        if (P == Allocator) return false;
    }
    return true;
}

/// Checks every public function of `T`: `create` takes an allocator, no
/// other function does. Returns how many functions were checked.
fn checkOnlyCreateTakesAllocator(comptime T: type) usize {
    var checked: usize = 0;
    for (@typeInfo(T).@"struct".decl_names) |name| {
        if (@typeInfo(@TypeOf(@field(T, name))) != .@"fn") continue;
        const is_create = std.mem.eql(u8, name, "create");
        if (takesNoAllocator(@field(T, name)) == is_create) {
            @compileError("SPEC 5.1: " ++ @typeName(T) ++ "." ++ name ++ " breaks the allocator rule");
        }
        checked += 1;
    }
    return checked;
}

test "5.1: only create takes an allocator (checked at compile time)" {
    // Every public function is checked, so a new one cannot slip past.
    const arena_fns = comptime checkOnlyCreateTakesAllocator(Arena);
    const pool_fns = comptime checkOnlyCreateTakesAllocator(terasering.Pool(u64));
    // Arena: create, deinit, alloc, reset, used, capacity, bytes, allocator.
    try testing.expectEqual(8, arena_fns);
    // Pool: create, deinit, allocate, free, get, set, count, capacity, reset,
    // setGenerationForTest.
    try testing.expectEqual(10, pool_fns);
}
