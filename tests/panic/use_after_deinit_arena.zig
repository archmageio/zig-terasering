//! Must end in a panic: use of an Arena after deinit (SPEC section 3.5).

const std = @import("std");
const terasering = @import("terasering");

pub fn main(init: std.process.Init) !void {
    var arena: terasering.Arena = try .create(init.gpa, 16);
    arena.deinit();
    _ = try arena.alloc(1, 1);
}
