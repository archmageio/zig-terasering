# How Terasering works in this port

This page shows how the port turns the Terasering specification into Zig, in diagrams. Each diagram follows the code in `src/` as of release 0.3.1. Results quoted here are Measured and come from [CONFORMANCE.md](CONFORMANCE.md) (Apple M1, Zig 0.17.1).

## 1. Overview

The allocator is a parameter. `create` is the only function that takes one, and the owner keeps it to give the block back in `deinit`. Every operation in between works inside the block, which is how SPEC guarantee 5.1 (no allocation after creation) shows in the signatures.

```mermaid
flowchart LR
    gpa["std.mem.Allocator<br/>chosen by the caller"]
    subgraph create_time["Creation: the only allocation"]
        ac["Arena.create(gpa, capacity)"]
        pc["Pool(T).create(gpa, slot_count)"]
    end
    subgraph hot["Hot path: no allocator call"]
        aops["alloc, reset, used, capacity, bytes"]
        pops["allocate, free, get, set, count, reset"]
    end
    subgraph end_time["Release: the stored allocator"]
        ad["Arena.deinit()"]
        pd["Pool(T).deinit()"]
    end
    gpa --> ac --> aops --> ad
    gpa --> pc --> pops --> pd
    ad -. "gives the block back" .-> gpa
    pd -. "gives the block back" .-> gpa
```

## 2. What the compiler checks, and what the program checks

Zig checks types and error sets at compile time. It cannot track who owns a value, so a double release and a use after release are run time checks. They use `@panic`, which stays in every build mode, ReleaseFast included.

```mermaid
flowchart TB
    subgraph comptime_side["Compile time"]
        c1["Pool(T) refuses a T with pointers<br/>isTrivial(T), @compileError"]
        c2["Every failure is in an error set<br/>CreateError, AllocError, HandleError"]
        c3["build.zig refuses a compiler other than 0.17.x, patch 1 or later"]
        c4["Test: only create takes an Allocator<br/>walks every public function"]
    end
    subgraph runtime_side["Run time, every build mode"]
        r1["deinit twice<br/>panic: double release"]
        r2["any call after deinit<br/>panic: use after release"]
        r3["Arena.bytes outside the used part<br/>panic"]
        r4["Arena.allocator() given foreign memory<br/>panic"]
    end
    comptime_side ~~~ runtime_side
```

## 3. Arena

### 3.1 States

The block field is optional. `deinit` sets it to `null`, so the arena knows when it has been released.

```mermaid
flowchart LR
    c(["create(gpa, capacity)"]) -- "capacity 0" --> inv["error.InvalidArgument<br/>nothing allocated"]
    c -- "allocator fails" --> oom["error.OutOfMemory"]
    c -- "block obtained" --> live["Live<br/>block set, cursor 0"]
    live -- "alloc" --> mv["cursor moves forward"] --> live
    live -- "reset" --> z["cursor = 0, block kept"] --> live
    live -- "deinit" --> rel["Released<br/>block given back, block = null"]
    rel -- "deinit again, or any other call" --> p["panic, every build mode"]
```

### 3.2 `alloc(size, alignment)`

The result is an offset from the block start, the form the specification uses. `bytes(offset, len)` turns it into a checked slice.

```mermaid
flowchart TB
    start(["alloc(size, alignment)"]) --> live{"block released?"}
    live -- yes --> panic["panic: use of Arena after release"]
    live -- no --> s0{"size == 0?"}
    s0 -- yes --> inv["error.InvalidArgument"]
    s0 -- no --> al{"alignment a power of two<br/>from 1 to 16?"}
    al -- no --> inv
    al -- yes --> up["start = alignUp(cursor, alignment)<br/>end = start + size<br/>checked adds"]
    up --> fit{"overflow, or end > capacity?"}
    fit -- yes --> full["error.Full<br/>cursor unchanged"]
    fit -- no --> ok["cursor = end<br/>return start"]
```

### 3.3 `Arena.allocator()`: the arena as a `std.mem.Allocator`

This layer is outside the specification (section 6 allows it), so standard containers can use the arena. The block start is aligned to 16 only. For an alignment above 16 an aligned offset is not an aligned address, so the layer aligns the address instead.

```mermaid
flowchart TB
    req["alloc(len, alignment)"] --> a16{"alignment <= 16?"}
    a16 -- yes --> spec["the SPEC alloc<br/>offset aligned, so the address is too"]
    a16 -- no --> addr["bump on addresses<br/>base + cursor aligned up<br/>padding counts in used"]
    spec --> res{"fits?"}
    addr --> res
    res -- yes --> ptr["pointer into the block"]
    res -- no --> oom["null, seen as error.OutOfMemory"]
    fr["free(memory)"] --> last{"last allocation?"}
    last -- yes --> back["cursor moves back"]
    last -- no --> keep["nothing happens<br/>reset reclaims it"]
    rs["resize(memory, new_len)"] --> last2{"last allocation?"}
    last2 -- yes --> grow["grow or shrink in place, if it fits"]
    last2 -- no --> shrink["shrink only"]
```

## 4. Pool

### 4.1 Block layout

`create` makes one allocation that holds the slots and the free stack. `T` is known at compile time, so the slot type and the layout are fixed there.

```mermaid
flowchart LR
    subgraph block["One block, aligned to max(16, alignment of a slot)"]
        direction LR
        s["slots: capacity x Slot<br/>value: T<br/>generation: u32<br/>occupied: bool"]
        f["free stack: capacity x u32<br/>slot 0 on top at creation"]
        s --- f
    end
```

### 4.2 Handles

A handle is two `u32` values: the slot index and the generation it was issued with. `Handle` is one type for every pool, so a handle from a `Pool(A)` passed to a `Pool(B)` compiles, and is then checked like any other handle (SPEC section 4.2).

```mermaid
flowchart TB
    h(["get, set or free with Handle{index, generation}"]) --> r{"index < capacity?"}
    r -- no --> ih["error.InvalidHandle"]
    r -- yes --> o{"slot occupied, and<br/>generation equal?"}
    o -- no --> st["error.Stale"]
    o -- yes --> op{"which call?"}
    op -- get --> g["return the value"]
    op -- set --> s["replace the value<br/>generation unchanged"]
    op -- free --> fr["occupied = false<br/>generation +%= 1, wraps<br/>push index on the free stack"]
```

### 4.3 Slot reuse

The free list is last in, first out. After a free, every older handle to that slot is stale.

```mermaid
sequenceDiagram
    participant C as Caller
    participant P as Pool(u32), capacity 2
    C->>P: allocate(10)
    P-->>C: Handle{0, 0}
    C->>P: free(Handle{0, 0})
    Note over P: slot 0 generation 0 to 1, slot 0 back on top
    C->>P: allocate(20)
    P-->>C: Handle{0, 1}
    C->>P: get(Handle{0, 0})
    P-->>C: error.Stale
    C->>P: reset()
    Note over P: occupied slots get generation + 1, free stack in initial order
```

## 5. Results

The conformance runner reads the SPEC vector files, converts each argument with `std.math.cast`, and skips a case only when a value cannot be represented, as SPEC section 7.1 allows.

```mermaid
flowchart LR
    v["vectors/*.json<br/>proposed-vectors/*.json"] --> pre["prescan every case<br/>size, align, capacity, handle"]
    pre --> fits{"every value fits<br/>usize or u32?"}
    fits -- no --> skip["skip, with the reason"]
    fits -- yes --> run["run the ops against Arena or Pool"]
    run --> cmp{"same result and state<br/>as expected?"}
    cmp -- yes --> pass["pass"]
    cmp -- no --> fail["fail"]
```

Measured, Apple M1, Zig 0.17.1, 2026-12-14:

| Target | Tests | `vectors/arena.json` | `vectors/pool.json` | Skipped because |
| :-- | :-- | :-- | :-- | :-- |
| aarch64-macos, Debug and ReleaseSafe | 59 of 59, 4 of 4 panic runs | 14 pass, 2 skip | 16 pass, 1 skip | negative arguments (`usize` has no sign) |
| wasm32-wasi, Debug and ReleaseSafe | 59 of 59, 4 of 4 panic programs | 13 pass, 3 skip | 15 pass, 2 skip | the same, plus values above 32 bits |

No case fails. Details and the proposed vector files are in [CONFORMANCE.md](CONFORMANCE.md).
