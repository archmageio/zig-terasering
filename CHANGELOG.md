# Changelog

All notable changes to this project are documented in this file. Versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Changed

- README: installation with `zig fetch --save`, since the repository is now public. Vendoring is no longer needed.

## [0.3.0] - 2026-12-14

### Changed

- `Arena.allocator()` serves alignments above 16. The block start is aligned to 16 only, so the layer aligns the address instead of the offset, and the padding counts in `used`. Before, such a request failed as `OutOfMemory`. The SPEC `alloc` is unchanged and still refuses alignments above 16 as `InvalidArgument`.

### Added

- Tests: `std.heap.testAllocatorAligned` (alignments up to 64) runs against `Arena.allocator()`, and a test places the block 16 bytes past a 4096 boundary so that an aligned offset is not an aligned address.
- docs/CONFORMANCE.md: results on a 32-bit target (`wasm32-wasi` under Node.js WASI).

## [0.2.0] - 2026-12-14

Release for use by other projects. No change to any SPEC behavior: the same vectors pass and the same three cases are skipped. Requires Zig 0.17.1.

### Added

- `build.zig` checks the compiler version at compile time and requires 0.17.x with patch 1 or later, and no pre-release build. The check also runs when the package is used as a dependency. Zig 0.17.1 parses `minimum_zig_version` in `build.zig.zon` but does not enforce it.
- README: installation by vendoring with a path dependency, since the repository is private and `zig fetch` cannot read it.
- README: the Terasering logo.
- Tests: the conformance runner reads numbers above `i64` as `i128`, checks handles in `expect` before the first op, and makes its skip lists and runner tests depend on the size of `usize`. No 32-bit target has been run as part of the release checks. The compile-time SPEC 5.1 test now walks every public function instead of a fixed list.

### Fixed

- `Pool(T).setGenerationForTest` checks its index.
- `Pool(T)` block layout: the free stack starts right after the slots, stated by a compile-time assertion instead of an unreachable runtime check.
- The 4.2 unit test now checks that every slot starts at generation 0, not only that it starts unoccupied.
- Documentation: `std.heap.MemoryPool(T)` always grows (a fixed capacity needs `std.heap.memory_pool.Extra`); a stale slice passed to `allocator().free` after `reset` is detected only while it lies beyond the cursor; the function signatures alone do not prove SPEC 5.1; every measured result names the machine and Zig version; the README no longer claims behavior identical to the Swift port, which has not been compared directly.

## [0.1.0] - 2026-12-14

First release. Implements SPEC.md v0.1, revision 1. Requires Zig 0.17.1.

### Added

- `Arena`: `create`, `alloc`, `reset`, `used`, `capacity`, `deinit`, and `bytes` (a convenience outside the SPEC).
- `Arena.allocator()`: the arena as a `std.mem.Allocator`. `free` and `resize` reclaim or grow only the last allocation, `remap` never moves memory, and an alignment above 16 fails as `OutOfMemory`.
- `Pool(T)` for trivial `T`: `create`, `allocate`, `free`, `get`, `set`, `count`, `capacity`, `reset`, `deinit`, with 32-bit generational handles. Slots and free list live in one block.
- Defined panics for a double `deinit` and for use after `deinit`, in every build mode.
- Conformance runner over the SPEC vector files. Measured on Apple M1 with Zig 0.17.1: all cases pass except three negative-argument cases that `usize` cannot represent, skipped as SPEC 7.1 allows. See `docs/CONFORMANCE.md`.
- Generation wrap test (SPEC 7.4), guarantee 5.1 check with a counting allocator, and release panic checks.
