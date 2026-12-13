//! The examples from README.md, compiled and run as tests.

const std = @import("std");
const terasering = @import("terasering");
const testing = std.testing;

test "README: arena" {
    const gpa = testing.allocator;

    var arena: terasering.Arena = try .create(gpa, 64 * 1024);
    defer arena.deinit();

    const offset = try arena.alloc(16, 8); // offset 0
    const header = arena.bytes(offset, 16);
    @memset(header, 0); // memory is not zeroed for you

    arena.reset(); // every offset from before is now invalid
    try testing.expectEqual(0, arena.used());
}

test "README: pool" {
    const gpa = testing.allocator;

    const Session = struct { user_id: u64, expires_at: i64 };
    var sessions: terasering.Pool(Session) = try .create(gpa, 1024);
    defer sessions.deinit();

    const h = try sessions.allocate(.{ .user_id = 7, .expires_at = 1_700_000_000 });
    const s = try sessions.get(h); // a copy, not a pointer
    try testing.expectEqual(7, s.user_id);

    try sessions.free(h);
    const again = sessions.get(h); // error.Stale, not a use after free
    try testing.expectError(error.Stale, again);
}

test "README: arena as std.mem.Allocator" {
    const gpa = testing.allocator;

    var arena: terasering.Arena = try .create(gpa, 64 * 1024);
    defer arena.deinit();

    for (0..3) |request| {
        defer arena.reset(); // everything this request allocated is released here
        const a = arena.allocator();
        var list: std.ArrayList(u32) = .empty;
        try list.append(a, @intCast(request));
        const text = try std.fmt.allocPrint(a, "request {d}", .{request});
        try testing.expect(text.len > 0);
    }
}

test "README: handling errors" {
    var pool: terasering.Pool(u32) = try .create(testing.allocator, 1);
    defer pool.deinit();
    const h = try pool.allocate(1);
    const result = pool.allocate(2);
    try testing.expectError(error.Full, result);
    pool.free(h) catch |err| switch (err) {
        error.InvalidHandle => unreachable, // index was issued by this pool
        error.Stale => return err,
    };
}
