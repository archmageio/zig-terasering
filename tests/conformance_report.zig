//! `zig build conformance`: prints the conformance report for every vector file.

const std = @import("std");
const conformance = @import("conformance.zig");

const files = [_]struct { label: []const u8, bytes: []const u8 }{
    .{ .label = "vectors/arena.json", .bytes = @embedFile("vectors/arena.json") },
    .{ .label = "vectors/pool.json", .bytes = @embedFile("vectors/pool.json") },
    .{ .label = "proposed-vectors/arena-additions.json", .bytes = @embedFile("proposed-vectors/arena-additions.json") },
    .{ .label = "proposed-vectors/pool-additions.json", .bytes = @embedFile("proposed-vectors/pool-additions.json") },
};

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var file_writer: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &file_writer.interface;

    var failed: usize = 0;
    for (files) |f| {
        var report = try conformance.run(init.gpa, f.bytes);
        defer report.deinit();
        try report.write(out, f.label);
        try out.writeAll("\n");
        failed += report.countOf(.failed);
    }
    try out.print("zig {s}, {t}, {t}-{t}\n", .{
        @import("builtin").zig_version_string,
        @import("builtin").mode,
        @import("builtin").cpu.arch,
        @import("builtin").os.tag,
    });
    try out.flush();
    if (failed != 0) return error.ConformanceFailed;
}
