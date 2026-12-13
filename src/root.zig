//! Terasering: a bump arena and a typed pool with generational handles.
//! Implements SPEC.md v0.1, revision 1.

const std = @import("std");

test {
    std.testing.refAllDecls(@This());
}
