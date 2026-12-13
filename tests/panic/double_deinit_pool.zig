//! Must end in a panic: a second deinit of a Pool (SPEC section 3.5).

const std = @import("std");
const terasering = @import("terasering");

pub fn main(init: std.process.Init) !void {
    var owner: terasering.Pool(u32) = try .create(init.gpa, 16);
    owner.deinit();
    owner.deinit();
}
