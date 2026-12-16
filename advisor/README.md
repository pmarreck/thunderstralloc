# Advisor

Turns a recorded allocation trace (TSA1, `docs/TRACE_FORMAT.md`) into a
recommendation: use a thunderstralloc policy, stay with the native
allocator, or abstain. It never switches anything itself.

1. `tsa1.lua` reads the trace, merges the threads' event sequences into one
   causal sequence (each thread's events in its own order, each object's
   allocation before its reallocations and release), maps objects to
   reusable slots, and writes a replay program (TSR1, below).
2. Each language's benchmark replays the program through every policy and
   that language's native allocator, timing the part to choose on and the
   held-out part separately, with one cache per recorded thread.
3. `decide.lua` decides from those measurements.

## Decision

Ratios are native CPU per operation over policy CPU per operation, paired
by measurement round; above 1 means the policy is cheaper.

- Abstain when the trace cannot support a decision: fewer than 10,000
  allocations, a log that lost more than half the run, more than 1% of
  allocations untracked, fewer than three rounds, or no native
  measurements.
- Consider only policies whose peak idle memory is within the budget (by
  default a quarter of the recorded live peak, at least 64 KiB). If none
  is, stay native.
- Stay native if the best policy's median ratio is within the noise band
  (default 5%).
- Abstain if the best policy is cheaper in the median but not in every
  round, or if the held-out part does not confirm it.
- Otherwise recommend it, with both ratios.

A run that used several threads carries a caveat: the replay runs them on
one thread, so contention inside the native allocator is not reproduced.

## TSR1 replay programs

All integers little-endian.

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | Magic `TSR1` |
| 4 | 4 | Version, 1 |
| 8 | 4 | Threads |
| 12 | 4 | Slots: the most objects live at once |
| 16 | 4 | Operations |
| 20 | 4 | Split: operations in the part to choose on; the rest is held out |
| 24 | 12 × operations | Operations |

Each operation: operation (1 allocate, 2 release, 3 reallocate), recorded
thread, base-2 logarithm of the alignment, a reserved zero byte, slot (u32),
size in bytes (u32; the new size for a reallocation). A program ends by
releasing every object still live, so a replay can repeat it.

## Tests

`luajit advisor/test.lua` checks the reader, the merge, slot assignment,
the encoding and every decision rule on fixed inputs. Measured outcomes
depend on the host and are not asserted in tests.
