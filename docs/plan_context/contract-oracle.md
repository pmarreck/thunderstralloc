# Contract oracle evidence

The shared scenarios in `contract/scenarios/` run through each language's
public API. After every step each runner reconciles its own record of live
backing blocks against live allocations and every cache's audited idle
blocks (see `contract/README.md`). The oracle does not use the library's
class arithmetic.

## Mutation check (2026-12-16)

Each mutant changed one or two lines of a copy of the cache source, built
in a scratch directory with its own build cache. The working checkout was
not modified. All 17 scenarios ran against each mutant.

| Mutant | Zig failures | Rust failures |
|---|---:|---:|
| A taken block stays on its idle list (`take` skips the unlink) | 6 | 6 |
| Idle accounting skipped when a block joins a list | 14 | 14 |
| Reuse disabled (`take` always misses) | 8 | 8 |

Both languages failed the same scenarios at the same lines. The first mutant
showed that totals alone are insufficient: counts still balanced while a
block stayed listed. The runners now audit each list against its count and
reconcile individual idle blocks with the recorder. Before that change the
mutant corrupted a list and crashed inside `trim`; it was detected only as a
crash. A failed scenario now leaks its caches instead of tearing them down.

Reproduce by copying `zig/` or `rust/` and `contract/` to a scratch
directory (excluding `.zig-cache`, `zig-out` and `target`), applying one
mutation to `src/cache.zig` or `thunderstralloc/src/cache.rs`, building the
runner and running it on `contract/scenarios/*.scn`.

## Known limits

- The recorder cannot see memory inside the backing allocator, so it
  checks block identity and size, not the allocator's internal state.
- Payload patterns are checked at every step for live blocks. Idle block
  contents are not checked, because a free list may write into them.
- Thread scenarios are sequential: one thread acts at a time. Concurrent
  races need separate tests (see PLAN.md).
