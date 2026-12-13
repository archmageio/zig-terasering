//! Terasering: a bump arena and a typed pool with generational handles.
//! Implements SPEC.md v0.1, revision 1.

const std = @import("std");

pub const arena = @import("arena.zig");
pub const Arena = arena.Arena;

/// Every error name of the SPEC (section 6). Each operation returns a subset.
pub const Error = error{ InvalidArgument, OutOfMemory, Full, InvalidHandle, Stale };

test {
    std.testing.refAllDecls(@This());
    _ = arena;
}
