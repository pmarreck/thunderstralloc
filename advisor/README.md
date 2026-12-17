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
- Before recommending a cache on multithreaded work, check for
  [reuse on the freeing thread](#worker-reuse). Otherwise a strong
  timing result could reflect idle blocks from replay warmup.
- Recommend the winner that passes these checks, with both ratios and
  the estimated share when available.

A run that used several threads carries a caveat: the replay runs them on
one thread, so contention inside the native allocator is not reproduced.
Thread CPU includes kernel work during the measured passes. After the
warm-up, replay can miss page faults and memory mapping costs that
the application pays at startup. Replayed ratios
depend on the harness: Zig caching policies rate up to 20 to 26% lower in
program replay than in the fixture benchmark (`bench/harness-agreement`).

## Worker reuse

For the highest-ranked cache within the memory budget, the advisor
checks each multithreaded input separately. The first fraction below
counts eligible requests that could use a previously freed block. The
second counts eligible cross-thread releases that could supply a later
request on the freeing thread. Both are **upper bounds**.

```text
  selection reuse upper bound for powcap: 16256/16384 eligible requests, 16256/16384 cross-thread releases could be reused
  held-out reuse upper bound for powcap: 0/16384 eligible requests, 0/16384 cross-thread releases could be reused
```

Here the first input is a two-worker ring. Both workers allocate 64
boxes before the first release. The held-out input has a dedicated
consumer that never allocates. Even a convincing CPU win on these
two inputs would produce `abstain`.

The [analysis](reuse.lua) follows the order within each recorder lane.
Each release can supply one later request in the same size class on
that lane. Giving transferred blocks priority and ignoring evictions
and capacity limits yields the largest possible number of matches.
Actual cache hits can be lower. A high bound alone cannot earn a
recommendation.

- The built-in policies cache requests up to 16 KiB with alignment up
  to 16 bytes. An in-class resize keeps its block. A resize across
  classes requests the new block and releases the old one on the
  resizing thread. These counts can differ from the recording's raw
  cross-thread release count, which tracks the original object.
- With `--split`, the second part preserves live allocations but starts
  with no idle blocks. With `--validate`, the recordings are independent.
  Neither warmup nor the cleanup releases added for replay can supply
  matches.
- If either part has eligible cross-thread releases and **zero possible
  reuse overall**, the advisor withholds a cache recommendation. If only
  local reuse is possible, it warns and keeps the CPU and memory checks.
  The advisor also withholds cache recommendations when multithreaded
  evidence is incomplete, recorder lanes were shared, the merge dropped
  events or the held-out part contains only cleanup.
- A prior `stay-native` or `abstain` decision stands. Standard allocator
  alternatives remain eligible. The report names the cache it analyzed
  even if a standard allocator wins.

See the [ripgrep results](../docs/plan_context/worker-scaling.md#checking-worker-reuse-in-the-advisor)
for a comparison across real inputs.

## Choosing a Rust allocation path

Use `--lang rust --native system` and select the interface the program uses.

| Option | What gets timed | Input |
|---|---|---|
| `--rust-path direct` (default) | Direct calls to a worker's `Cache` over `System` | One cache per recorded thread, replayed serially |
| `--rust-path threadcached` | `GlobalAlloc` calls through `&'static ThreadCached`, including thread-local lookup and reentry checks | One recorded thread in each input |

Both modes use System's own resize operation outside the cache. Direct
replay measures capacity separately and can count both blocks during a
resize that copies data. Global replay reads peak idle capacity from the
actual thread cache, including warm-up. Neither measures the application's
resident memory.

A thread binds to its first pool. Global replay therefore starts a fresh
process for each policy and control in each round and rotates their order.
Only the replayed operations use the allocator under test. Process startup,
trace parsing and warm-up are outside the thread CPU measurements.
Use `--validate` for a separate input or `--split` for two parts of one
trace. A multithreaded trace on either side fails with a diagnostic,
including a recording where multiple threads shared one lane.

In the [rustfmt comparison](../docs/plan_context/applications.md#comparing-rust-allocation-paths),
the decision for the same policy changed from `recommend` with direct
calls to `stay-native` with `ThreadCached` on both hosts. Verify CPU,
peak memory and output in the application before switching.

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

`./test` runs `advisor/test.lua` for the reader, merge, slot assignment,
encoding, sample validation and decision rules. It also runs
`advisor/test-threadcached` against a real export and the packaged Rust
benchmark. It checks both split modes, all policies, the controls, and
rejection of multithreaded inputs. The measured winner depends on the host.

[Worker reuse tests](test-reuse.lua) hold CPU samples fixed while varying
the release pattern, alignment, size, resize path and recording quality.
Both native contract runners check the advisor's class boundaries for
every cache preset. Both packaged replay tools also run the ring and
one-way examples through the CLI.
