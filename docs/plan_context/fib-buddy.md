# Fibonacci buddy evidence

Implementation: `zig/src/fib_buddy.zig` and
`rust/thunderstralloc/src/fib_buddy.rs`. Contract: `docs/CONTRACT.md`.

## Correctness checks

- Unit tests in each language replay seeded random sequences (5 seeds, 3
  region sizes, 3,000 steps each). After every step they check, without the
  buddy's own bookkeeping, that live blocks are disjoint and inside the
  region and that their sizes sum to the allocated total; then a region
  audit walks every block to confirm the blocks tile the region exactly and
  that the free lists list each free block once. After releasing everything
  the region must merge back into a single block.
- Hand-computed tests cover a split chain, the 2-unit block that cannot
  split, overflow to the backing allocator, and metadata of half a byte per
  unit.
- `contract/fib-buddy.vectors` holds five seeded replays up to 50,000 steps
  on regions up to 46,368 units. Each runner hashes every allocation offset
  plus the split and merge counts through its language's public API. The
  Zig and Rust implementations produced every hash independently.

The randomized test found one defect during development: with sizes 1, 2,
3, 5, ... a 2-unit block cannot split, yet a 1-unit request could be served
from one, either directly or by descending from a 5-unit block through its
2-unit child. The audit reported the gap; the fix excludes that path.

## Cost with the cache policy held fixed

One worker, one seed, x86-64 Linux, before the full measurement:

| Trace | SmpAllocator | buddy alone | quarter64 | quarter64 over buddy | fib64 | fib64 over buddy |
|---|---:|---:|---:|---:|---:|---:|
| phase | 17.4 | 57.3 | 14.9 | 14.1 | 16.1 | 17.8 |
| log2048 | 17.2 | 57.7 | 15.6 | 18.1 | 16.6 | 22.1 |
| uniform | 18.2 | 48.9 | 15.6 | 15.1 | 16.1 | 16.1 |

Nanoseconds of thread CPU per release-and-allocate step. Held capacity
(phase, seed 211): the buddy alone peaks at 3,354,608 bytes for 2,663,296
requested; quarter64 over the buddy at 5,281,216 because quarter classes
round again to Fibonacci sizes; fib64 over the buddy matches fib64 over
SmpAllocator exactly (3,702,992). Zig and Rust rows agree exactly.

## Fragmentation as measured

Internal fragmentation is the held capacity over the requested peak: the
buddy alone held 1.26 times the requested peak on phase and 1.28 times on
log2048 (seed 211). External fragmentation was assessed only indirectly: a
7.8 MiB region per worker never overflowed on any fixture trace (the
benchmark aborts if it does), and every test sequence merged back into one
block. A direct external measure, such as the largest free block over the
free total at peak, is not recorded.
