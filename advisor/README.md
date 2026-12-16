# Advisor

Turns a recorded allocation trace (TSA1, `docs/TRACE_FORMAT.md`) into a
recommendation: use a thunderstralloc policy, switch to another standard
allocator, stay with the native allocator, or abstain. It never switches
anything itself.

1. `tsa1.lua` reads the trace, merges the threads' event sequences into one
   causal sequence (each thread's events in its own order, each object's
   allocation before its reallocations and release), maps objects to
   reusable slots, and writes a replay program (TSR1, below).
2. Each language's benchmark replays the program through every policy and
   that language's standard allocators (SmpAllocator and libc's malloc for
   Zig, System for Rust), timing the part to choose on and the held-out
   part separately, with one cache per recorded thread. Each block's first
   word carries a marker, as programs usually write a pointer-sized field
   first.
3. `decide.lua` decides from those measurements.

## Decision

Ratios are native CPU per operation over policy CPU per operation, paired
by measurement round; above 1 means the policy is cheaper. Native is the
allocator the program uses now (`--native`). The other standard allocators
compete like policies; when one wins, the advice is to switch to it, and
its own retention is not measured.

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
- Given the CPU the program spent in the recorded run
  (`--program-cpu-ms`), stay native unless the per-operation saving over
  every operation of the run comes to at least 1% of it (`--min-saving`).
  On Linux the estimated savings were 0.3% for ripgrep and 0.4% for the
  Zig compiler. Rebuilt programs showed no consistent CPU gain. Use CPU
  measurements from the replay host and check that the recording represents
  its workload. For example, Zig used different backends on Linux and macOS
  in the [application tests](../docs/plan_context/applications.md).
- Otherwise recommend it, with both ratios and the estimated share.

A run that used several threads carries a caveat: the replay runs them on
one thread, so contention inside the native allocator is not reproduced.
Thread CPU includes kernel work during the measured passes. After the
warm-up, replay can miss page faults and memory mapping costs that
the application pays at startup. Replayed ratios
depend on the harness: Zig caching policies rate up to 20 to 26% lower in
program replay than in the fixture benchmark (`bench/harness-agreement`).

Rust recommendations apply to a direct `Cache` per recorded thread.
The timed path uses `System` as its backing, including for resizes outside
the cache. The separate capacity counter can count both blocks during a
resize that copies data.

An application that installs `ThreadCached` as its global allocator also
pays for thread-local access and reentry checks. In the
[rustfmt replay](../docs/plan_context/applications.md#comparing-rust-allocation-paths),
the decision for the same policy changed from `recommend` with direct
calls to `stay-native` with `ThreadCached` on both hosts. Verify CPU,
peak memory and output with the path the application actually uses.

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
