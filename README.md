<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-white.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/logo-dark.png">
    <img src="docs/assets/logo-dark.png" alt="Terasering for Zig: arena and pool allocators" width="420">
  </picture>
</h1>

Two allocators for hot paths, with a fixed capacity chosen at creation:

- **`Arena`**: a bump allocator over one block. `alloc` moves a cursor and returns an offset. `reset` drops everything at once.
- **`Pool(T)`**: a fixed array of typed slots with a free list. Every slot carries a generation, so a handle to a freed value is reported as `error.Stale` instead of reading whatever now lives in the slot.

This is the Zig port of the Terasering specification (SPEC v0.1, revision 1), the same specification the Swift port ([archmageio/swift-terasering](https://github.com/archmageio/swift-terasering)) implements. It runs the same conformance vectors. Measured on Apple M1 with Zig 0.17.1: every case passes except three cases with negative arguments, which `usize` cannot represent and which SPEC section 7.1 allows a port to skip. The two ports have not been compared against each other directly. See [docs/CONFORMANCE.md](docs/CONFORMANCE.md).

## Requirements

Zig **0.17.1**. `build.zig.zon` declares `minimum_zig_version = "0.17.1"`, but Zig 0.17.1 does not enforce that field, so `build.zig` checks the compiler itself and stops with a compile error on anything other than a 0.17.x release with patch 1 or later (pre-release builds included). Zig is pre-1.0 and its standard library changes between minor releases, so other versions are not supported. No dependencies outside the Zig standard library.

## Installation

The repository is private. `zig fetch` cannot read a private GitHub repository (it does not use git credentials), so vendor the package into your project.

1. Copy release 0.3.0 into your project, for example under `vendor/terasering`. Either as a git submodule:

   ```sh
   git submodule add git@github.com:archmageio/zig-terasering.git vendor/terasering
   git -C vendor/terasering checkout v0.3.0
   ```

   or as a plain copy:

   ```sh
   git clone --branch v0.3.0 git@github.com:archmageio/zig-terasering.git vendor/terasering
   rm -rf vendor/terasering/.git
   ```

2. Declare it as a path dependency in your `build.zig.zon`. A path dependency needs no hash:

   ```zig
   .dependencies = .{
       .terasering = .{ .path = "vendor/terasering" },
   },
   ```

3. Import the module in your `build.zig`:

   ```zig
   const terasering = b.dependency("terasering", .{ .target = target, .optimize = optimize });
   exe.root_module.addImport("terasering", terasering.module("terasering"));
   ```

To upgrade, check out or copy a newer tag into the same folder. Checked with a consumer project on Apple M1 with Zig 0.17.1 (plain copy, git submodule, and path dependency).

## Examples

These examples are compiled and run as tests in [tests/examples.zig](tests/examples.zig). There, `gpa` is `std.testing.allocator` and the request loop runs over a fixed range.

### Arena

```zig
var arena: terasering.Arena = try .create(gpa, 64 * 1024);
defer arena.deinit();

const offset = try arena.alloc(16, 8); // offset 0
const header = arena.bytes(offset, 16);
@memset(header, 0); // memory is not zeroed for you

arena.reset(); // every offset from before is now invalid
```

### Pool

```zig
const Session = struct { user_id: u64, expires_at: i64 };
var sessions: terasering.Pool(Session) = try .create(gpa, 1024);
defer sessions.deinit();

const h = try sessions.allocate(.{ .user_id = 7, .expires_at = 1_700_000_000 });
const s = try sessions.get(h); // a copy, not a pointer

try sessions.free(h);
const again = sessions.get(h); // error.Stale, not a use after free
```

### Arena as `std.mem.Allocator`

```zig
var arena: terasering.Arena = try .create(gpa, 64 * 1024);
defer arena.deinit();

while (nextRequest()) |request| {
    defer arena.reset(); // everything this request allocated is released here
    const a = arena.allocator();
    var list: std.ArrayList(u32) = .empty;
    try list.append(a, request.id);
    const text = try std.fmt.allocPrint(a, "request {d}", .{request.id});
    // ...
}
```

`allocator()` is a convenience layer outside the SPEC. `free` reclaims memory only when it is the last allocation, `resize` grows only the last allocation in place, `remap` never moves memory, and an alignment above 16, which the SPEC `alloc` refuses, is served by aligning the address inside the block. The padding counts in `used`. A request that does not fit fails as `error.OutOfMemory`.

## API

| SPEC | Zig | Errors |
| :-- | :-- | :-- |
| arena `create(capacity)` | `Arena.create(gpa, capacity_bytes: usize)` | `InvalidArgument`, `OutOfMemory` |
| `alloc(size, align)` | `arena.alloc(size: usize, alignment: usize) usize` | `InvalidArgument`, `Full` |
| `reset()` | `arena.reset()` | none |
| `used()`, `capacity()` | `arena.used()`, `arena.capacity()` | none |
| release | `arena.deinit()` | none (panics if called twice) |
| pool `create(capacity)` | `Pool(T).create(gpa, slot_count: usize)` | `InvalidArgument`, `OutOfMemory` |
| `allocate(value)` | `pool.allocate(value: T) Handle` | `Full` |
| `free(handle)` | `pool.free(handle)` | `InvalidHandle`, `Stale` |
| `get(handle)` | `pool.get(handle) T` | `InvalidHandle`, `Stale` |
| `set(handle, value)` | `pool.set(handle, value)` | `InvalidHandle`, `Stale` |
| `count()`, `capacity()` | `pool.count()`, `pool.capacity()` | none |
| `reset()` | `pool.reset()` | none |
| release | `pool.deinit()` | none (panics if called twice) |

Each function returns its own small error set, so a `switch` on the error is exhaustive. `terasering.Error` is the union of all five SPEC error names. `Handle` is `struct { index: u32, generation: u32 }`.

Only `create` takes a `std.mem.Allocator`; `deinit` uses the one `create` stored. The other operations never call an allocator (SPEC 5.1). Two tests check this: a compile-time test fails the build if any public function other than `create` has a `std.mem.Allocator` parameter, and a counting allocator shows at run time that the hot path makes no allocator calls. A signature cannot prove the second part on its own, because every operation can reach the stored allocator.

`Pool(T)` accepts only trivial element types: integers, floats, `bool`, enums, `void`, error sets, and arrays, vectors, optionals, error unions, structs and unions made of those. A type that contains a pointer or slice is a compile error.

## Guarantees

1. **No allocation after creation.** Only `create` and `deinit` touch the allocator. Measured with a counting allocator (Apple M1, Zig 0.17.1, Debug and ReleaseSafe): 100000 iterations of every hot-path operation make the same allocator calls as 1 iteration (2 allocations and 2 frees in total, for one arena and one pool). See [docs/CONFORMANCE.md](docs/CONFORMANCE.md).
2. **No reference counting or garbage collection.** Zig has neither.
3. **Deterministic cleanup.** The block is freed by `deinit`, which you call through `defer` right after `create`.
4. **Defined failure.** Every SPEC failure is a Zig error. A second `deinit`, or any use of an arena or pool after `deinit`, is a `@panic` with a message that starts with `terasering:`. `@panic` is not a safety check, so this holds in every build mode, including ReleaseFast.

## Non-guarantees

The library does **not** provide:

- **Zeroing or initialization of memory.** Arena memory and the values of free pool slots are undefined. Write before you read.
- **Destruction of elements.** Pool elements are trivial values and nothing runs when they are freed or reset.
- **Protection against use of an arena offset or slice after `reset`.** Offsets from `alloc` and slices from `bytes` or `allocator()` stay usable as numbers and pointers after `reset` and then name memory that may be handed out again. This is not detected. (Passing such a slice back to `free` or `resize` of `allocator()` panics only while the slice still lies beyond the cursor. Once new allocations have moved the cursor past it, the call is accepted and can even move the cursor. Reading or writing the slice is never detected.)
- **Thread safety.** An arena or pool has one owner. Sharing one across threads needs external synchronization.

Limits specific to this port:

- **Release is a runtime check, not a compile-time one.** Zig has no destructors and no move-only types. A missing `defer x.deinit()` is a leak that `std.testing.allocator` reports in tests, not a compile error.
- **Copies of the owner are not tracked.** `Arena` and `Pool(T)` are plain structs. If you copy one and call `deinit` on both copies, the second call is not detected by Terasering (the allocator may still detect the double free). Pass owners by pointer.
- **Handles are not tied to a pool.** A `Handle` from one pool, used on another pool, is checked only against that other pool's slots.

## Generation wrap limit

Generations are 32-bit and wrap from 4294967295 to 0. A handle never names a value other than the one it was issued for, **except** after its slot has been freed 4294967296 times: then an old handle matches again. A test in [tests/spec_checks.zig](tests/spec_checks.zig) demonstrates both the wrap and this limit.

## When the standard library is enough

Zig already has allocators, so check these first:

- **`std.heap.FixedBufferAllocator`** is enough when you need a bump allocator over a buffer you own and do not need SPEC error names, offsets, or the same behavior as other Terasering ports. It also reclaims the last allocation on `free` and has `reset`.
- **`std.heap.ArenaAllocator`** is enough for "free everything at once" when the total size is not bounded up front. It grows; `Arena` never does.
- **`std.heap.MemoryPool(T)`** is enough when you hold pointers to pooled items and never keep one past `destroy`. It returns `*T` and does not detect a stale pointer. For a fixed capacity, use `std.heap.memory_pool.Extra(T, .{ .growable = false })` with `initCapacity`; `MemoryPool(T)` itself always grows.

Use `Pool(T)` when a reference to an object can outlive the object (sessions, jobs, connections, entities) and a stale reference must be reported as an error instead of reading reused memory. Use `Arena` when you want fixed capacity with SPEC behavior that matches the other ports.

## Testing

```sh
zig build test                          # Debug
zig build test -Doptimize=ReleaseSafe
zig build conformance                   # prints the per-case vector report
zig build fmt                           # format check
```

Every test that allocates uses `std.testing.allocator` (directly or through a wrapper), which fails the test on any leak or double free. The panic programs in `tests/panic/` use the allocator of `std.process.Init` and are checked only for their panic.

## Documentation

- [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md): how the arena, the pool and the allocator layer work, in diagrams.
- [docs/CONFORMANCE.md](docs/CONFORMANCE.md): every measured result, with the machine and the Zig version.
- [CHANGELOG.md](CHANGELOG.md).

## License

Apache-2.0. See [LICENSE](LICENSE).
