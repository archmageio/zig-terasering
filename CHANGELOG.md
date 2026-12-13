# Changelog

All notable changes to this project are documented in this file. Versions follow [Semantic Versioning](https://semver.org/).

## [0.1.0] - 2026-12-14

First release. Implements SPEC.md v0.1, revision 1. Requires Zig 0.17.1.

### Added

- `Arena`: `create`, `alloc`, `reset`, `used`, `capacity`, `deinit`, and `bytes` (a convenience outside the SPEC).
- `Arena.allocator()`: the arena as a `std.mem.Allocator`. `free` and `resize` reclaim or grow only the last allocation, `remap` never moves memory, and an alignment above 16 fails as `OutOfMemory`.
- `Pool(T)` for trivial `T`: `create`, `allocate`, `free`, `get`, `set`, `count`, `capacity`, `reset`, `deinit`, with 32-bit generational handles. Slots and free list live in one block.
- Defined panics for a double `deinit` and for use after `deinit`, in every build mode.
- Conformance runner over the SPEC vector files. Measured on Apple M1 with Zig 0.17.1: all cases pass except three negative-argument cases that `usize` cannot represent, skipped as SPEC 7.1 allows. See `docs/CONFORMANCE.md`.
- Generation wrap test (SPEC 7.4), guarantee 5.1 check with a counting allocator, and release panic checks.
