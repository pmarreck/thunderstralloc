# Shared contract scenarios

Each `scenarios/*.scn` file is run by both runners through their public
APIs: `thunderstralloc-contract` (Rust) and `thunderstralloc-contract-zig`.
The expectations live here once, not in either language.

## Grammar

One step per line. Tokens are separated by spaces; `#` starts a comment.
Sizes and counts are decimal integers.

```text
policy PRESET [KEY=VALUE ...]      first step, exactly once
[TARGET] alloc NAME SIZE [align=N] [fails]
[TARGET] free NAME
[TARGET] realloc NAME SIZE [fails]
[TARGET] trim
[TARGET] expect KEY=VALUE ...
fail N
worker W
exit W
same NAME NAME | differ NAME NAME | moved NAME | stayed NAME
```

`PRESET` is one of `native`, `last_block`, `pow1`, `pow64`, `powcap`,
`quarter64`, `quartercap`, `fib64` and `hybrid`. Policy keys override it:
`spacing=pow2|quarter|fibonacci`, `blocks=N`, `class_bytes=N`, `last=0|1`,
`max_size=N` and `idle_bytes=N`.

`TARGET` selects who performs an operation:

- omitted: the main thread's cache;
- `pool`: the pool's thread-safe path (`alloc`, `free` and `realloc` only);
- `on W`: worker W's cache, on worker W's thread.

`worker W` starts a thread with its own cache. `exit W` tears that cache down
(Zig `deinit`, Rust drop) and joins the thread. Names are global: a block
allocated on one thread may be released on another.

`alloc` fills the block with a pattern unique to the name. `free` and
`realloc` verify it. `realloc` keeps the name and preserves the pattern up to
the smaller size. `fails` expects the operation to fail and the original
block, if any, to remain live and intact. `fail N` makes the next N backing
allocations, or growing backing resizes, fail.

`same` and `differ` compare the most recent addresses of two names, live or
released. `moved` and `stayed` compare a name's address before and after its
latest `realloc`.

`expect` checks counters. Cache keys (for the target's cache): `hits`,
`misses`, `passthrough`, `released`, `idle_blocks`, `idle_bytes`,
`peak_idle_bytes`. Backing keys (process-wide): `backing_allocs`,
`backing_frees`, `backing_live_blocks`, `backing_live_bytes`.

## Independent oracle

Each runner wraps its backing allocator in a recorder that keeps the address
and size of every live backing block. After every step it checks, without
using the library's class arithmetic:

1. every live allocation starts a distinct live backing block that is at
   least as large as the request;
2. live backing blocks do not overlap;
3. backing blocks not held by live allocations equal the sum of idle blocks
   reported by all caches, in count and in bytes;
4. every live allocation still holds its pattern.
