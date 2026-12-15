# Conformance

Conformance against the Terasering specification, SPEC.md v0.1 revision 1 (SPEC section 7).

## Environment of the measured results

Every result in this file is **measured**, on:

| Item | Value |
| :-- | :-- |
| Machine | Apple M1, 16 GiB, macOS 26.5, aarch64-macos |
| Compiler | Zig 0.17.1, official tarball from ziglang.org (SHA-256 checked against the download index) |
| Build modes | Debug and ReleaseSafe, each from an empty `.zig-cache` |
| Date | 2026-12-14 |
| Commands | `zig build test`, `zig build test -Doptimize=ReleaseSafe`, `zig build conformance` |

The tables below that name no other machine are for release 0.3.0 on this Apple M1. Release 0.3.1 was measured on x86_64-linux; see the section "x86_64-linux (release 0.3.1)" at the end. Not measured: any other machine, operating system, target or compiler version.

## Vector files

The files in [tests/vectors/](../tests/vectors/) and [tests/proposed-vectors/](../tests/proposed-vectors/) are byte-identical copies of the files in the ARCHMAGE repository (`codedhims/Works/Workbench/Terasering/`, commit `1f9ecc4`). They are read with `std.json` and embedded in the test binary with `@embedFile`.

| File | SHA-256 |
| :-- | :-- |
| `vectors/arena.json` | `1ec5d8cfbb217ef73e5f321f0779c078472859b7d198d4c59b996f532eb8b2da` |
| `vectors/pool.json` | `d213372f64c5fca23bbdf813144d63b11606588cf30ea79474eb9fe8b0d8b25c` |
| `proposed-vectors/arena-additions.json` | `8fdf650393fcff45400e7dabead5c8b33616438982830bdde33c4bd845fd3364` |
| `proposed-vectors/pool-additions.json` | `6a4497b021a9dd79806f943f9d04e6664f3d5a132bb8676b0eae3c9c82e1389c` |

Numbers are parsed into `std.json.Value` and read as `i128`, which holds every `u64`: `std.json` gives an `i64` when the number fits and a number string when it does not, and the runner parses the string. Each argument, and each handle in an `expect`, is then converted to the port's type (`usize` for capacity, size and align; `u32` for handle index and generation) with `std.math.cast`. When a conversion fails, the whole case is skipped before its first op runs. Tests in `tests/conformance.zig` check both rules with 18446744073709551615 and with a handle index of 4294967296.

## Results: vectors/ (the conformance set)

| File | Cases | Passed | Skipped | Failed |
| :-- | --: | --: | --: | --: |
| `vectors/arena.json` | 16 | 14 | 2 | 0 |
| `vectors/pool.json` | 17 | 16 | 1 | 0 |

Same result in Debug and ReleaseSafe.

### Skipped cases

SPEC section 7.1 allows a port to skip a case whose values its argument type cannot hold. All three skips are negative arguments, which `usize` cannot represent. For this port, the SPEC section 2 rule "a negative argument is `InvalidArgument`" cannot occur: a negative value does not compile as a `usize` argument.

| File | Case | Reason (as printed by the runner) |
| :-- | :-- | :-- |
| `vectors/arena.json` | negative capacity is rejected at creation | argument capacity = -1 cannot be represented by usize |
| `vectors/arena.json` | negative size and negative align are invalid | argument size = -1 cannot be represented by usize |
| `vectors/pool.json` | negative capacity is rejected at creation | argument capacity = -1 cannot be represented by usize |

The test `tests/conformance.zig` fails if a case is skipped that is not in this list, or if a case in this list is not skipped.

Cases that need values above 32 bits run and pass on this 64-bit target: arena sizes 4294967296 and 9007199254740991 (`Full`), pool capacity 4294967296 (`InvalidArgument`, before any memory is requested), and handle index and generation 4294967295. On a target with a 32-bit `usize`, the arena sizes and the pool capacity would be skipped by the same conversion rule; the handle values would still run, because handle fields are `u32` on every target. The section "32-bit target" below shows the measured result.

## Results: proposed-vectors/ (reported separately)

The proposed files hold the 17 cases that revision 1 already merged into `vectors/`. They are run as well, and reported on their own.

| File | Cases | Passed | Skipped | Failed |
| :-- | --: | --: | --: | --: |
| `proposed-vectors/arena-additions.json` | 8 | 6 | 2 | 0 |
| `proposed-vectors/pool-additions.json` | 9 | 8 | 1 | 0 |

Skipped: the same three negative-argument cases as above, with the same reasons.

## The runner can fail

Two checks show that a pass means the vectors were run:

- A test feeds the runner a vector file with two wrong expectations and checks that it reports exactly two failures (`tests/conformance.zig`).
- Measured once by hand: changing the generation increment in `Pool.free` from 1 to 2 made 5 cases of `vectors/pool.json` fail, for example "free list is last in, first out: op 5: expected handle (1, 1), got handle (1, 2)". The change was then reverted.

## SPEC section 7, items 2 to 4

| Item | How it is met | Where |
| :-- | :-- | :-- |
| 2. Non-guarantees documented | README, section "Non-guarantees": zeroing, destruction, use after `reset`, thread safety, plus port-specific limits | [README.md](../README.md) |
| 3. Guarantee 5.1 | A counting allocator wraps `std.testing.allocator` and counts calls to `alloc`, `resize`, `remap` and `free`. One arena and one pool run every hot-path operation (`alloc`, `used`, `reset`, `allocate`, `set`, `get`, `count`, `free`, pool `reset`) 1 time and 100000 times. Measured: both runs make 2 `alloc` calls, 0 `resize`, 0 `remap`, 2 `free`. A checksum of the returned values equals its closed form (66n + n(n - 1)) for both runs, and every operation that can fail is called with `try`, so no error path ran | `tests/spec_checks.zig` |
| 3. Guarantee 5.1, by signature | A compile-time test walks every public function of `Arena` (8) and `Pool(u64)` (10) and fails the build unless `create` takes a `std.mem.Allocator` and no other function does. It sees only parameters of type `std.mem.Allocator`, not the allocator stored in the struct, so the run-time count above is the check that matters | `tests/spec_checks.zig` |
| 3. Guarantee 5.2 | Zig has no reference counting and no garbage collector, so there is nothing to count | |
| 4. Generation wrap | A test-only function, `Pool(T).setGenerationForTest`, sets a slot's generation. Tests check the wrap from 4294967295 to 0 on `free` and on `reset`, and show the documented limit: after the wrap an old handle names the new value. The function is a compile error outside test builds | `tests/spec_checks.zig` |

## Release (SPEC 3.5 and 4.6)

Zig cannot make a second release a compile error. This port makes it a defined panic. Four programs in `tests/panic/` each break the rule once (double `deinit` and use after `deinit`, for the arena and for the pool). The build runs each one and requires that it ends with `SIGABRT` and prints the expected `terasering:` message.

Measured: all four end as required in Debug and ReleaseSafe. They also end as required in ReleaseFast, because `@panic` is not a safety check and is kept in every mode. ReleaseFast is not a supported test mode and is reported only for information.

A test with an injected bug (double `deinit` returning silently) made the `double_deinit_arena` run fail, so the check is not vacuous. Measured once by hand, then reverted.

## Leak checks

Every test that allocates uses `std.testing.allocator`, directly or through a wrapper, and fails on a leak or a double free. Some tests allocate nothing (for example the overflow test of `bump` and the compile-time signature test). The panic programs use the allocator of `std.process.Init` and are checked only for their panic. Creation failure paths are covered with `std.testing.checkAllAllocationFailures` and `std.testing.failing_allocator`.

| Mode | Unit tests (`src/`) | Conformance | SPEC checks | Examples | Panic runs |
| :-- | --: | --: | --: | --: | --: |
| Debug | 42 pass | 8 pass | 5 pass | 4 pass | 4 of 4 |
| ReleaseSafe | 42 pass | 8 pass | 5 pass | 4 pass | 4 of 4 |

Total: 59 tests and 4 panic runs per mode, no leaks reported.

## 32-bit target

Measured on 2026-12-14 on the same machine, with Zig 0.17.1. No 32-bit emulator is installed, so the target is `wasm32-wasi` (32-bit `usize`), run under the WASI support of Node.js 24.13.0. Each test file was built with `zig test -target wasm32-wasi --test-no-exec` and each program with `zig build-exe -target wasm32-wasi`, outside `zig build`, because the build cannot run a foreign binary without wasmtime.

| Mode | Unit tests (`src/`) | Conformance | SPEC checks | Examples | Panic runs |
| :-- | --: | --: | --: | --: | --: |
| Debug | 42 pass | 8 pass | 5 pass | 4 pass | 4 of 4 |
| ReleaseSafe | 42 pass | 8 pass | 5 pass | 4 pass | 4 of 4 |

Conformance report on wasm32, ReleaseSafe:

| File | Passed | Skipped | Failed |
| :-- | --: | --: | --: |
| `vectors/arena.json` | 13 | 3 | 0 |
| `vectors/pool.json` | 15 | 2 | 0 |
| `proposed-vectors/arena-additions.json` | 5 | 3 | 0 |
| `proposed-vectors/pool-additions.json` | 7 | 2 | 0 |

The extra skips are the values `usize` cannot hold on this target: one arena case with sizes 4294967296 and 9007199254740991, and pool capacity 4294967296. They are skipped by the SPEC 7.1 rule, as predicted above. Handle index and generation 4294967295 run and pass.

WebAssembly has no signals. Each panic program printed its expected `terasering:` message and then stopped with a WebAssembly trap (exit status 134 from the runner script), instead of `SIGABRT`. The runner script is not part of the repository.

## x86_64-linux (release 0.3.1)

| Item | Value |
| :-- | :-- |
| Machine | Intel Xeon E5-2630 v4, 6 virtual CPUs, 5.8 GiB, Debian GNU/Linux 13.8, kernel 6.12.118, x86_64-linux |
| Compiler | Zig 0.17.1, official tarball from ziglang.org (SHA-256 checked against the download index, minisign signature checked) |
| Build modes | Debug and ReleaseSafe |
| Date | 2026-12-15 |
| Commands | `zig build test`, `zig build test -Doptimize=ReleaseSafe`, `zig build conformance` in both modes |

The vector files are the same bytes as above (same SHA-256).

| Mode | Unit tests (`src/`) | Conformance | SPEC checks | Examples | Panic runs |
| :-- | --: | --: | --: | --: | --: |
| Debug | 44 pass | 8 pass | 5 pass | 4 pass | 4 of 4 |
| ReleaseSafe | 44 pass | 8 pass | 5 pass | 4 pass | 4 of 4 |

Total: 61 tests and 4 panic runs per mode, no leaks reported. The two unit tests added in 0.3.1 check that `Arena.create` and `Arena.deinit` do not write to the block, and that on Linux an untouched 16 MiB block over `std.heap.page_allocator` has no resident page right after `create`.

| File | Passed | Skipped | Failed |
| :-- | --: | --: | --: |
| `vectors/arena.json` | 14 | 2 | 0 |
| `vectors/pool.json` | 16 | 1 | 0 |
| `proposed-vectors/arena-additions.json` | 6 | 2 | 0 |
| `proposed-vectors/pool-additions.json` | 8 | 1 | 0 |

Same result in Debug and ReleaseSafe. The skipped cases are the three negative-argument cases listed above.

Resident pages of a fresh arena, measured with `mincore` by the Linux test on a 16 MiB block over `std.heap.page_allocator`, in Debug and in ReleaseSafe:

| Release | Resident pages right after `create` |
| :-- | --: |
| 0.3.0 | 4096 of 4096 |
| 0.3.1 | 0 of 4096 |

The 0.3.0 figure comes from running the new test against the 0.3.0 `create`, which fills the block with undefined bytes through `alignedAlloc`.

