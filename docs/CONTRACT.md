# Allocation contract

Both native implementations follow these rules. Shared scenarios in
`contract/` exercise them through each language's public API.

## Objects

- **Backing allocator.** The caller's ordinary thread-safe allocator: any Zig
  `std.mem.Allocator` that tolerates calls from any thread (for example
  `std.heap.smp_allocator` or `std.heap.c_allocator`), or any Rust
  `GlobalAlloc` (by default `std::alloc::System`). Thunderstralloc never
  installs itself globally.
- **Pool.** A backing allocator plus a policy. It is immutable after creation
  and safe to share between threads when the backing allocator is.
- **Cache.** Idle blocks held for one owner. Create one per worker.

## Capacity mapping

A request is *cached* when the policy holds blocks, its alignment is at most
16 bytes, its size is between 1 byte and `max_size`, and its class may hold a
block (a per-class limit above zero, or the single-block policy). A cached
request of `n` bytes receives a block whose capacity is the class capacity of
`ceil(n / 16)` units, allocated from the backing allocator with 16-byte
alignment. Every other request passes to the backing allocator unchanged.

The mapping depends only on the policy and the request, so every cache of a
pool, and the pool itself, computes the same capacity when a block is
released. A block may therefore be released through any cache of its pool or
through the pool, on any thread. Releasing it through a different pool is a
contract violation.

Class spacings are powers of two, quarter steps (four classes per doubling
above four units) and Fibonacci numbers of units. Capacities range up to
2^20 units (16 MiB).

## Reuse and retention

- Released cached blocks go to the owner's idle lists, LIFO per class, while
  the class limit and the cache's idle-byte budget allow. Otherwise they go to
  the backing allocator.
- A class limit is the lesser of `blocks_per_class` and, when
  `bytes_per_class` is nonzero, `bytes_per_class / class capacity`.
- With `last`, the most recently released block is held in front of the
  bins and reused only by a request of the same class. Native Zig and Rust
  interfaces report a block's requested size at release, not its capacity,
  so a held block cannot serve a request from another class. The
  feasibility study's slack rule needed the capacity and is not implemented.
- `max_idle_bytes` bounds the idle capacity one cache holds, including the
  single held block. Idle blocks store their list link in their first word,
  so metadata is fixed per cache (`classes × (pointer + count)`).
- `trim` and cache teardown (Zig `deinit`, Rust `Drop`) return every idle
  block to the backing allocator. Whether its pages then leave memory is the
  backing allocator's policy: in testing, macOS's system allocator kept a
  freed 4 MiB block resident, while Zig's page-backed large path and
  direct mappings released theirs.

## Threads and lifetime

- **Rust.** A `Cache` borrows its pool and is used through `&mut self`, so
  one thread uses it at a time. Other threads release blocks through their
  own cache or through `&Pool`.
- **Rust whole-program selection.** `&'static ThreadCached` implements
  `GlobalAlloc`. The compiler requires a pool that outlives every thread.
  Each thread's first request creates its cache in thread-local storage.
  Thread exit tears it down. A
  block released on another thread goes to that thread's cache. Reentrant
  requests (for example while thread-local storage registers its
  destructor) and requests after a thread's cache is destroyed use the pool
  directly. A second allocator on the same thread uses its own pool
  directly, leaving the first allocator's cache alone.
- **Zig.** The thread that calls `Cache.init` owns the cache. Its allocator
  handle may be used from any thread: non-owner calls bypass the idle lists
  and use the pool's thread-safe path. `deinit` must run on the owner before
  it exits. It releases idle blocks and retires the cache, after which every
  call through the handle takes the pool path. The handle stays valid while
  the `Cache` memory does.
- Remote releases never queue behind an owner. A block handed out by a worker
  that has since exited is released at once through the releasing thread's
  cache or the pool, without another worker starting.

## Resizing

- Cached blocks resize in place only within their class. Zig `resize`
  returns false and `remap` returns null otherwise. Rust `reallocate`
  allocates, copies the smaller size and releases the old block.
- When both sizes pass through, resizing is delegated to the backing
  allocator. In Zig a refused remap makes the caller allocate, copy and
  free, which counts as another pass-through request; Rust calls the
  backing `realloc` once.
- A failed resize or reallocation leaves the original block live and
  unchanged.

## Failure and edge cases

- A backing failure returns `error.OutOfMemory` (Zig) or `AllocError` (Rust)
  and leaves cache state unchanged.
- Rust zero-size requests return a non-null dangling pointer aligned to the
  request. It must not be dereferenced, and releasing it does nothing. Zig's
  allocator interface never passes zero-size requests to an implementation.
- A policy whose `max_size` exceeds 16 MiB is rejected.

## Fibonacci buddy backing

`FibBuddy` is an alternative backing allocator over one region of a
Fibonacci number of 16-byte units, taken from the caller's allocator. A
free block of index k (k >= 2) splits into a left child of index k - 1 and
a right child of index k - 2; freed buddies merge back into their parent.
Following Cranston and Thomas (1975), each block keeps a left-buddy bit and
an inheritance bit, so merging needs no tree. Four bits per unit live
outside the region (block start, free, and the two buddy bits); a free
block keeps its list links and size index in its first 16 bytes.

- A request maps to the smallest Fibonacci size that holds it. Splitting
  keeps the smallest child that can still produce that size. A 2-unit block
  cannot split, so it never serves a 1-unit request.
- Requests larger than the region, over-aligned requests and requests that
  find the region full go to the backing allocator, and their releases are
  routed there by address.
- A spin lock serializes region operations, so a pool may share one region
  between threads.
- With a cache in front, keeping the cache policy fixed isolates the
  buddy's contribution. Fibonacci class spacing matches the buddy's sizes;
  other spacings round twice.

## Not yet covered

Over-aligned requests always pass through; there are no alignment-specific
bins. Zig has no thread-local front end comparable to `ThreadCached`. See
PLAN.md.
