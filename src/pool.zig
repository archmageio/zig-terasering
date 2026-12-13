//! Typed pool with generational handles (SPEC section 4).
//!
//! Only `create` takes a `std.mem.Allocator`; `deinit` uses the one stored
//! by `create`. Every other operation works inside the block the pool already owns
//! and never calls an allocator (SPEC guarantee 5.1). The counting-allocator
//! test in tests/spec_checks.zig checks this at run time.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

/// Names one pool slot (SPEC section 4.1).
pub const Handle = struct {
    index: u32,
    generation: u32,
};

/// Errors of `Pool(T).create`.
pub const CreateError = error{ InvalidArgument, OutOfMemory };

/// Errors of `free`, `get` and `set`.
pub const HandleError = error{ InvalidHandle, Stale };

/// Largest pool capacity: a limit of the handle format (SPEC section 4.3).
pub const max_capacity: usize = std.math.maxInt(u32);

/// True when values of `T` are plain bytes: no pointers, so nothing to own,
/// reference or clean up (SPEC section 2, "Trivial type").
pub fn isTrivial(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum", .error_set => true,
        .array => |info| isTrivial(info.child),
        .vector => |info| isTrivial(info.child),
        .optional => |info| isTrivial(info.child),
        .error_union => |info| isTrivial(info.payload),
        .@"struct" => |info| inline for (info.field_types, info.field_attrs) |F, attrs| {
            if (!attrs.@"comptime" and !isTrivial(F)) break false;
        } else true,
        .@"union" => |info| inline for (info.field_types) |F| {
            if (!isTrivial(F)) break false;
        } else true,
        .pointer, .@"fn", .@"opaque", .type, .noreturn, .comptime_int, .comptime_float => false,
        .undefined, .null, .enum_literal, .frame, .@"anyframe", .spirv => false,
    };
}

/// A pool of `T` values. `T` must be trivial (see `isTrivial`).
pub fn Pool(comptime T: type) type {
    if (!isTrivial(T)) {
        @compileError("terasering: Pool element type must be trivial (no pointers): " ++ @typeName(T));
    }

    return struct {
        const Self = @This();

        pub const Element = T;

        const Slot = struct {
            value: T,
            generation: u32,
            occupied: bool,
        };

        /// Alignment of the block start. At least 16, more if `T` needs it.
        pub const block_alignment: std.mem.Alignment = .max(.@"16", .of(Slot));

        const Block = []align(block_alignment.toByteUnits()) u8;

        /// Allocator that owns the block. Used only by `create` and `deinit`.
        gpa: Allocator,
        /// The one block that holds `slots` and `free_stack`. `null` after `deinit`.
        block: ?Block,
        slots: []Slot,
        /// Free list as a stack. The top is `free_stack[free_len - 1]`.
        free_stack: []u32,
        free_len: u32,

        /// Obtains one block for `slot_count` slots and its free list.
        /// `slot_count` must be from 1 to 4294967295. O(slot_count).
        pub fn create(gpa: Allocator, slot_count: usize) CreateError!Self {
            if (slot_count == 0 or slot_count > max_capacity) return error.InvalidArgument;
            const layout = try blockLayout(slot_count);
            const block = try gpa.alignedAlloc(u8, block_alignment, layout.total);

            // The block start is aligned to `block_alignment`, which is at
            // least `@alignOf(Slot)`, and `free_offset` is a multiple of
            // `@alignOf(u32)`, so both casts keep their alignment.
            const slots_ptr: [*]Slot = @ptrCast(@alignCast(block.ptr));
            const free_ptr: [*]u32 = @ptrCast(@alignCast(block.ptr + layout.free_offset));

            var self: Self = .{
                .gpa = gpa,
                .block = block,
                .slots = slots_ptr[0..slot_count],
                .free_stack = free_ptr[0..slot_count],
                .free_len = 0,
            };
            for (self.slots) |*slot| slot.* = .{ .value = undefined, .generation = 0, .occupied = false };
            self.rebuildFreeList();
            return self;
        }

        /// Releases the block. A second call, or any use of the pool after
        /// this call, panics with a message that starts with "terasering:"
        /// in every build mode.
        pub fn deinit(self: *Self) void {
            const block = self.block orelse @panic("terasering: double release of Pool");
            self.gpa.free(block);
            self.* = .{ .gpa = self.gpa, .block = null, .slots = &.{}, .free_stack = &.{}, .free_len = 0 };
        }

        /// Stores `value` in the slot on top of the free list. O(1).
        pub fn allocate(self: *Self, value: T) error{Full}!Handle {
            self.assertLive();
            if (self.free_len == 0) return error.Full;
            self.free_len -= 1;
            const index = self.free_stack[self.free_len];
            const slot = &self.slots[index];
            slot.value = value;
            slot.occupied = true;
            return .{ .index = index, .generation = slot.generation };
        }

        /// Releases the slot named by `handle` and makes every handle to it
        /// stale. The slot becomes the next one `allocate` uses. O(1).
        pub fn free(self: *Self, handle: Handle) HandleError!void {
            const slot = try self.slotOf(handle);
            slot.occupied = false;
            slot.generation +%= 1;
            self.free_stack[self.free_len] = handle.index;
            self.free_len += 1;
        }

        /// Returns a copy of the value named by `handle`. O(1).
        pub fn get(self: *const Self, handle: Handle) HandleError!T {
            const slot = try self.slotOf(handle);
            return slot.value;
        }

        /// Replaces the value named by `handle`. O(1).
        pub fn set(self: *Self, handle: Handle, value: T) HandleError!void {
            const slot = try self.slotOf(handle);
            slot.value = value;
        }

        /// Number of occupied slots.
        pub fn count(self: *const Self) usize {
            self.assertLive();
            return self.slots.len - self.free_len;
        }

        /// The capacity given to `create`.
        pub fn capacity(self: *const Self) usize {
            self.assertLive();
            return self.slots.len;
        }

        /// Frees every occupied slot, which makes every issued handle stale,
        /// and restores the initial free list order. O(capacity).
        pub fn reset(self: *Self) void {
            self.assertLive();
            for (self.slots) |*slot| {
                if (slot.occupied) {
                    slot.occupied = false;
                    slot.generation +%= 1;
                }
            }
            self.rebuildFreeList();
        }

        /// Test-only: sets the generation of slot `index`, so the wrap rule
        /// can be tested without 4294967296 frees (SPEC section 7, item 4).
        pub fn setGenerationForTest(self: *Self, index: u32, generation: u32) void {
            if (!builtin.is_test) @compileError("setGenerationForTest is only available in tests");
            self.assertLive();
            if (index >= self.slots.len) @panic("terasering: setGenerationForTest index out of range");
            self.slots[index].generation = generation;
        }

        fn slotOf(self: *const Self, handle: Handle) HandleError!*Slot {
            self.assertLive();
            if (handle.index >= self.slots.len) return error.InvalidHandle;
            const slot = &self.slots[handle.index];
            if (!slot.occupied or slot.generation != handle.generation) return error.Stale;
            return slot;
        }

        /// Slot 0 on top, then 1, and so on (SPEC section 4.3).
        fn rebuildFreeList(self: *Self) void {
            const n = self.free_stack.len;
            for (self.free_stack, 0..) |*entry, i| entry.* = @intCast(n - 1 - i);
            self.free_len = @intCast(n);
        }

        fn assertLive(self: *const Self) void {
            if (self.block == null) @panic("terasering: use of Pool after release");
        }

        const Layout = struct { free_offset: usize, total: usize };

        /// Byte layout of the block: the slots, then the free stack.
        /// A size that does not fit in `usize` is `OutOfMemory`.
        fn blockLayout(slot_count: usize) error{OutOfMemory}!Layout {
            const slot_bytes = std.math.mul(usize, slot_count, @sizeOf(Slot)) catch return error.OutOfMemory;
            // `Slot` holds a `u32`, so its size is a multiple of `@alignOf(u32)`
            // and the free stack starts right after the slots.
            comptime std.debug.assert(@sizeOf(Slot) % @alignOf(u32) == 0);
            const free_offset = slot_bytes;
            const free_bytes = std.math.mul(usize, slot_count, @sizeOf(u32)) catch return error.OutOfMemory;
            const total = std.math.add(usize, free_offset, free_bytes) catch return error.OutOfMemory;
            return .{ .free_offset = free_offset, .total = total };
        }
    };
}

const testing = std.testing;
const IntPool = Pool(i32);

test "isTrivial accepts plain values and rejects pointers" {
    try testing.expect(isTrivial(i32));
    try testing.expect(isTrivial(void));
    try testing.expect(isTrivial(struct { x: f32, y: [3]u8, e: enum { a, b } }));
    try testing.expect(isTrivial(?u64));
    try testing.expect(isTrivial(union(enum) { a: u8, b: f64 }));
    try testing.expect(!isTrivial(*u8));
    try testing.expect(!isTrivial([]const u8));
    try testing.expect(!isTrivial(struct { name: []const u8 }));
    try testing.expect(!isTrivial([2]?*i32));
    try testing.expect(!isTrivial(std.mem.Allocator));
}

test "4.3 create: capacity 0 and above 4294967295 are InvalidArgument before any allocation" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    try testing.expectError(error.InvalidArgument, IntPool.create(failing.allocator(), 0));
    if (@bitSizeOf(usize) > 32) {
        try testing.expectError(error.InvalidArgument, IntPool.create(failing.allocator(), max_capacity + 1));
        try testing.expectError(error.InvalidArgument, IntPool.create(failing.allocator(), std.math.maxInt(usize)));
    }
    try testing.expectEqual(0, failing.allocations);
}

test "4.3 create: an allocator that fails gives OutOfMemory" {
    try testing.expectError(error.OutOfMemory, IntPool.create(testing.failing_allocator, 4));
    try testing.expectError(error.OutOfMemory, IntPool.create(testing.failing_allocator, max_capacity));
}

test "4.3 create: every allocation failure point is reported and leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var pool: IntPool = try .create(gpa, 8);
            defer pool.deinit();
        }
    }.run, .{});
}

test "4.3 create: one aligned block, empty, capacity kept" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    var pool: IntPool = try .create(failing.allocator(), 5);
    defer pool.deinit();
    try testing.expectEqual(1, failing.allocations);
    try testing.expect(std.mem.isAligned(@intFromPtr(pool.block.?.ptr), 16));
    try testing.expectEqual(0, pool.count());
    try testing.expectEqual(5, pool.capacity());
}

test "4.3 create: block alignment follows an element type that needs more than 16" {
    const Wide = struct { v: @Vector(16, u32) align(64) };
    var pool: Pool(Wide) = try .create(testing.allocator, 3);
    defer pool.deinit();
    try testing.expect(std.mem.isAligned(@intFromPtr(pool.block.?.ptr), 64));
    const h = try pool.allocate(.{ .v = @splat(7) });
    try testing.expectEqual(7, (try pool.get(h)).v[15]);
}

test "4.2 slot state: every slot starts unoccupied with generation 0" {
    var pool: IntPool = try .create(testing.allocator, 4);
    defer pool.deinit();
    for (0..4) |i| {
        // Unoccupied: even the right generation is Stale.
        try testing.expectError(error.Stale, pool.get(.{ .index = @intCast(i), .generation = 0 }));
    }
    try testing.expectEqual(0, pool.count());
    for (0..4) |i| {
        // Generation 0: the first handle of every slot carries it.
        try testing.expectEqual(Handle{ .index = @intCast(i), .generation = 0 }, try pool.allocate(0));
    }
}

test "4.3 create: initial free list gives slots in order 0, 1, 2" {
    var pool: IntPool = try .create(testing.allocator, 3);
    defer pool.deinit();
    for (0..3) |i| {
        const h = try pool.allocate(@intCast(i * 10));
        try testing.expectEqual(Handle{ .index = @intCast(i), .generation = 0 }, h);
    }
    try testing.expectError(error.Full, pool.allocate(99));
    try testing.expectEqual(3, pool.count());
}

test "4.4 allocate: Full changes nothing" {
    var pool: IntPool = try .create(testing.allocator, 1);
    defer pool.deinit();
    const a = try pool.allocate(7);
    try testing.expectError(error.Full, pool.allocate(8));
    try testing.expectEqual(7, try pool.get(a));
    try testing.expectEqual(1, pool.count());
}

test "4.4 free: InvalidHandle before Stale, then success raises the generation" {
    var pool: IntPool = try .create(testing.allocator, 2);
    defer pool.deinit();
    const a = try pool.allocate(1);
    try testing.expectError(error.InvalidHandle, pool.free(.{ .index = 2, .generation = 0 }));
    try testing.expectError(error.InvalidHandle, pool.free(.{ .index = std.math.maxInt(u32), .generation = 0 }));
    try testing.expectError(error.Stale, pool.free(.{ .index = 0, .generation = 1 }));
    try testing.expectError(error.Stale, pool.free(.{ .index = 1, .generation = 0 }));
    try testing.expectEqual(1, pool.count());
    try pool.free(a);
    try testing.expectEqual(0, pool.count());
    try testing.expectError(error.Stale, pool.free(a));
    const b = try pool.allocate(2);
    try testing.expectEqual(Handle{ .index = 0, .generation = 1 }, b);
}

test "4.4 get: same checks, no state change" {
    var pool: IntPool = try .create(testing.allocator, 2);
    defer pool.deinit();
    const a = try pool.allocate(5);
    try testing.expectError(error.InvalidHandle, pool.get(.{ .index = 2, .generation = 0 }));
    try testing.expectError(error.Stale, pool.get(.{ .index = 0, .generation = 4294967295 }));
    try testing.expectEqual(5, try pool.get(a));
    try testing.expectEqual(5, try pool.get(a));
    try testing.expectEqual(1, pool.count());
    try testing.expectEqual(Handle{ .index = 1, .generation = 0 }, try pool.allocate(6));
}

test "4.4 set: same checks, stores the value, keeps the generation" {
    var pool: IntPool = try .create(testing.allocator, 2);
    defer pool.deinit();
    const a = try pool.allocate(5);
    try testing.expectError(error.InvalidHandle, pool.set(.{ .index = 9, .generation = 0 }, 1));
    try testing.expectError(error.Stale, pool.set(.{ .index = 0, .generation = 1 }, 1));
    try pool.set(a, 9);
    try testing.expectEqual(9, try pool.get(a));
    try pool.free(a);
    try testing.expectError(error.Stale, pool.set(a, 1));
    try testing.expectEqual(Handle{ .index = 0, .generation = 1 }, try pool.allocate(0));
}

test "4.4 reset: raises only occupied slots, restores order, makes every handle stale" {
    var pool: IntPool = try .create(testing.allocator, 3);
    defer pool.deinit();
    const a = try pool.allocate(1);
    const b = try pool.allocate(2);
    try pool.free(a);
    pool.reset();
    try testing.expectEqual(0, pool.count());
    try testing.expectError(error.Stale, pool.get(b));
    try testing.expectEqual(Handle{ .index = 0, .generation = 1 }, try pool.allocate(0));
    try testing.expectEqual(Handle{ .index = 1, .generation = 1 }, try pool.allocate(0));
    try testing.expectEqual(Handle{ .index = 2, .generation = 0 }, try pool.allocate(0));
}

test "4.4 reset: an empty pool keeps every generation" {
    var pool: IntPool = try .create(testing.allocator, 2);
    defer pool.deinit();
    pool.reset();
    try testing.expectEqual(Handle{ .index = 0, .generation = 0 }, try pool.allocate(1));
    try testing.expectEqual(Handle{ .index = 1, .generation = 0 }, try pool.allocate(2));
}

test "4.5 LIFO reuse: the most recently freed slot is allocated next" {
    var pool: IntPool = try .create(testing.allocator, 5);
    defer pool.deinit();
    var hs: [5]Handle = undefined;
    for (&hs, 0..) |*h, i| h.* = try pool.allocate(@intCast(i));
    try pool.free(hs[3]);
    try pool.free(hs[0]);
    try pool.free(hs[4]);
    try testing.expectEqual(4, (try pool.allocate(0)).index);
    try testing.expectEqual(0, (try pool.allocate(0)).index);
    try testing.expectEqual(3, (try pool.allocate(0)).index);
    try testing.expectError(error.Full, pool.allocate(0));
}

test "4.5 a handle never names a value it was not issued for" {
    var pool: IntPool = try .create(testing.allocator, 1);
    defer pool.deinit();
    var old: [50]Handle = undefined;
    for (&old, 0..) |*h, i| {
        h.* = try pool.allocate(@intCast(i));
        try pool.free(h.*);
    }
    const current = try pool.allocate(1000);
    for (old) |h| try testing.expectError(error.Stale, pool.get(h));
    try testing.expectEqual(1000, try pool.get(current));
}

test "4.6 release: deinit frees the block exactly once" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    var pool: IntPool = try .create(failing.allocator(), 4);
    pool.deinit();
    try testing.expectEqual(null, pool.block);
    try testing.expectEqual(1, failing.deallocations);
}

test "element types: zero-size and struct elements work" {
    var unit: Pool(void) = try .create(testing.allocator, 2);
    defer unit.deinit();
    const u = try unit.allocate({});
    try unit.get(u);
    try unit.free(u);

    const Point = struct { x: i64, y: i64 };
    var points: Pool(Point) = try .create(testing.allocator, 2);
    defer points.deinit();
    const p = try points.allocate(.{ .x = 1, .y = -2 });
    try testing.expectEqual(Point{ .x = 1, .y = -2 }, try points.get(p));
}
