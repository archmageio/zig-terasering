//! Must end in a panic: use of a Pool after deinit (SPEC section 4.6).

const std = @import("std");
const terasering = @import("terasering");

pub fn main(init: std.process.Init) !void {
    var pool: terasering.Pool(u32) = try .create(init.gpa, 16);
    pool.deinit();
    _ = try pool.allocate(1);
}
