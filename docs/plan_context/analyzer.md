# Analyzer design

Goal (INTENT.md): applications opt into a C interface that records bounded
allocation statistics without payloads, and an offline advisor recommends a
policy, explains CPU and memory tradeoffs, and may favor the existing
allocator or report insufficient evidence. No automatic switching.

## Recorder: one Zig implementation behind a versioned C ABI

- `include/thunderstralloc_analysis.h` declares ABI version 1. The core is a
  Zig static library with no Zig-specific types at the boundary. Rust and Zig
  adapters both reach it only through the C ABI, so neither can bypass the
  public interface (see the multi-implementation contract skill). A Rust
  staticlib would bundle a second Rust runtime into Rust applications.
- The host supplies the recorder's memory at creation. The recorder never
  allocates, so instrumentation cannot recurse into the allocator it observes.
  `required_bytes(config)` sizes that memory; the size is the metadata bound.
- Events: allocate, release, reallocate (old and new size), and a phase
  marker. Each carries a host-supplied thread token. Pointers serve only as
  keys into a fixed open-addressing table that maps live blocks to object
  numbers; they are never stored in the event log or exported.
- Event log entries are 12 bytes: operation, thread index, alignment
  exponent, object number and size. When the log is full, recording stops
  and the export says so; counters keep running.
- Counters cover what the kickoff asked to observe: sizes (by class and
  alignment), concurrency (distinct and concurrent threads), lifetimes (in
  intervening allocations), live high-water marks (blocks and bytes),
  reallocations (in-class, cross-class), thread transfers (released on a
  thread other than the allocating one) and phases.
- A spin lock serializes recording. Its cost is part of the measured
  instrumentation overhead, reported with every profile.

## Export: a versioned trace without pointers or contents

`TSA1` magic, format version, counters, then the event log. Object numbers
replace addresses. Nothing in the export can reconstruct a pointer or a byte
of payload.

## Advisor

- Replays an exported trace through every policy and the native control on
  the host where it runs, in the chosen language, with one cache per
  recorded thread. A release on another thread goes to that thread's cache,
  as in the library. CPU is thread CPU time over repeated rounds; memory is
  held and idle capacity from an untimed replay.
- Held-out validation: choose on one part of the work (the first half of the
  trace, or a separate recorded run) and check the choice on the other.
- Outcomes: recommend a policy with its measured CPU ratio range and memory
  cost; stay native when no policy clears the noise band or the memory cost
  exceeds the stated budget; abstain when the evidence is insufficient (too
  few events, truncated logs that miss most of the run, or validation that
  disagrees with the choice).
- Limitation to report: replay is single-threaded, so contention inside the
  native allocator under real concurrency is not reproduced. The profile's
  concurrency counters flag when that matters.

## Representative work

Synthetic traces establish behavior on known patterns but are not evidence
about applications. Validation needs real programs: pinned upstream
applications built through Nix with the recording adapter installed, run on
real inputs, with a separate held-out input. Candidate choices and their
costs are listed in PLAN.md.

## Recorder evidence

Implementation: `zig/analysis/recorder.zig` behind `zig/analysis/abi.zig`;
interface `include/thunderstralloc_analysis.h`; trace format
`docs/TRACE_FORMAT.md`.

- Zig tests (`zig/analysis/recorder_test.zig`) call only the exported C
  functions: configuration and memory validation, every counter on a
  hand-computed scenario, an export that contains neither half of any
  address in either byte order (one block released, one live), full-log
  and full-table flags, 20,000 steps of table churn without a lost block,
  eight threads with exact counts, and null recorders.
- Mutants, each in a scratch copy, each caught by the intended test:
  deletion without backward shift (churn), transfers never counted
  (counters), the address logged in place of the object number (export),
  a full log not flagged (flags), lifetimes from the wrong origin
  (counters), and exclusion dropped under contention (concurrency, 3 of 3
  runs).
- The C consumer (`abi/analysis_consumer.c`) is a separate Nix package
  built from `abi/` only, against the header and static library the Zig
  package installs. Its first build found a real defect: the library was
  not position-independent, so default PIE executables could not link it.
- `abi/check-inventory` requires the header's declarations to equal the
  library's exports and every one to be called by a consumer. Controls: a
  header with an extra declaration and a consumer missing a call both
  fail.
- `zig/analysis/check-layout` requires the header's structs to match the
  Zig structs field by field (name, order, width). It runs in the Zig
  package build. Controls: two swapped fields, a widened field and a
  dropped field all fail. It exists because the consumer's scenario gives
  some fields equal values, so a swap of those would pass the consumer.
- The library's only undefined symbols are `memcpy` and `memset`.

## Adapters

- Rust: crate `thunderstralloc-record` (`rust/record`). `Recording<A>` is a
  switchable global allocator over a `'static` recorder; `Recorded<'r, A>`
  borrows its recorder, so the borrow checker keeps the recorder alive
  for every thread using it. The crate declares the C functions and
  mirrors the structs in `src/ffi.rs`; `abi/check-layout` compares them
  with the header in the Rust package build. It links the packaged
  library through `THUNDERSTRALLOC_ANALYSIS_LIB` and fails to build
  without it rather than searching.
- Zig: module `thunderstralloc_record` (`zig/record`) wraps any
  `std.mem.Allocator`. It imports the header through translate-c and links
  the library; it never imports the recorder's Zig source.
- Order of recording: allocations after the allocator returns, releases
  before the block goes back. A moved reallocation can let another thread
  reuse the old address first; the recorder then matches the oldest live
  entry for the address (test: "a moved block's old address reused before
  the move is recorded"; mutant returning the newest match fails it).
- Both adapters' tests check the same scenarios and the same expected
  event bytes. In `./test`, both benchmarks replay three fixture traces
  through their adapter, check allocations, releases and the live-byte
  peak against values computed from the trace alone, and must print
  identical export hashes.
- `./test`'s executable count caught a collision while adding the crate:
  its integration test was also named `global` and replaced the
  ThreadCached global test in the package. The Rust package now refuses
  duplicate test executable names.

## Instrumentation cost before the concurrency redesign

Thread CPU per release-and-allocate step, x86-64 Linux (pinned), seed 211,
one round; the recording subject wraps the native allocator:

| Trace | Zig smp, 1 | recording, 1 | Zig smp, 12 | recording, 12 | Rust System, 1 | recording, 1 | Rust System, 12 | recording, 12 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| phase | 17.3 | 78.8 | 88.7 | 17,485 | 58.6 | 96.2 | 77.9 | 13,623 |
| log2048 | 17.3 | 76.9 | 70.6 | 18,281 | 34.4 | 78.7 | 38.8 | 13,749 |
| uniform | 18.0 | 80.5 | 87.3 | 18,519 | 64.5 | 93.9 | 67.9 | 15,585 |

One worker pays about 30 to 60 ns per step (two recorded events). Twelve
workers pay 14 to 18 microseconds: every event takes the one spin lock, and
waiting threads spin, which counts as CPU time. This violates the bounded
overhead requirement; the recorder needs per-thread state.

## Concurrent recorder

Design (`zig/analysis/recorder.zig`, `zig/analysis/table.zig`):

- Lanes: each thread token claims a lane (counters, its own position in
  the log, a lock only it normally takes) through a lock-free token map.
  Threads beyond `max_threads` share the last lane, flagged.
- Log: lanes claim chunks of up to 256 events from one atomic cursor
  (smaller for small logs, so every lane can claim several). A lane leaves
  a chunk only when it is full, so a reader treats every claimed chunk as
  full except the lanes' current ones, which it reads under each lane's
  lock after reading the cursor. Nothing shared is written per event.
- Live table: shards by the top bits of a SplitMix64 hash of the address,
  each on its own cache line with its own lock; slots by the low bits. One
  exact shard up to 512 blocks; beyond that up to 64 shards, each limited
  to three quarters of its slots.
- Peaks: lanes publish their change in live totals after 64 blocks or
  64 KiB; peaks are raised to the published totals plus the lane's own
  pending change, so they are exact for one thread and within 64 blocks
  and 64 KiB per other thread otherwise.
- Interface unchanged except the reported memory alignment (128, one cache
  line per lane) and two semantics, both documented in the header and
  `docs/TRACE_FORMAT.md`: lifetimes count the allocating thread's own later
  allocations, and objects are numbered per thread, with byte 3 of each
  event naming the owner. Single-thread exports are byte-identical to the
  first recorder's: the three fixture hashes did not change.

Steps that each measurably helped (Zig, twelve workers, ns per step on
phase / log2048 / uniform):

| Version | phase | log2048 | uniform |
|---|---:|---:|---:|
| one lock (66e9284) | 17,485 | 18,281 | 18,519 |
| lanes, sharded table, per-chunk fill counters | 851 | 890 | 810 |
| fill counters moved into lanes (they false-shared) | 583 | 727 | 487 |
| one shard per cache line | 449 | 565 | 370 |

Separating the cursor from the read-mostly header made no measurable
difference and is kept for clarity. The remaining cost is cache-line
migration, not waiting: every event touches a shard chosen by address, so
its lock line and entry line were usually last written by another core
(the pinned CPUs span two CCDs). A per-thread table of young blocks, so
that same-thread releases touch no shared line, is the next step (PLAN
idea).

Current cost, x86-64 Linux, pinned, two rounds, ns of thread CPU per
release-and-allocate step:

| Trace | Zig smp 1 | recording 1 | smp 12 | recording 12 | Rust System 1 | recording 1 | System 12 | recording 12 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| phase | 17.1 | 73.9 | 93.3 | 433.7 | 58.6 | 114.6 | 69.5 | 530.3 |
| log2048 | 17.6 | 86.9 | 68.7 | 547.5 | 34.6 | 100.9 | 39.5 | 547.2 |
| uniform | 18.0 | 75.3 | 56.6 | 352.0 | 65.0 | 113.1 | 67.1 | 487.0 |

Retired instructions per step with one worker (phase, differenced over
8 and 16 passes): recording adds 521 in Zig and 473 in Rust, so the two
adapters cost the same; Rust's one-worker time rose about 20 ns from the
first recorder without more instructions.

Mutants of the concurrent recorder, each on a scratch copy, each caught:
the export ignoring lanes' partial chunks (counters, export order), every
thread in one lane (adapter scenarios, transfers), never publishing
(publish bound), lifetimes from the releasing thread's count (lifetimes),
the shard limit ignored (full-table flags), the lane lock dropped (shared
overflow lane, a new test), the shard lock dropped (concurrency, export
order), `find` returning the newest entry (moved-block race), and peaks
ignoring the lane's pending change (counters). With the shard limit
ignored, the first run hung in an unbounded probe loop; the shard's probe
loops are now bounded by its size, the mutant fails on an assertion
instead, and `./test` runs each test executable under a hang backstop.

## Advisor evidence

`advisor/` (LuaJIT): `tsa1.lua` reads TSA1 and builds TSR1 replay programs;
`decide.lua` holds the rule; `advise` runs a language's benchmark in
program mode and reports. Each benchmark replays programs with one cache
per recorded thread and also replays them through the recording adapter,
so every report states what recording costs on this host for this program.

- `advisor/test.lua` (in `./test`): parsing, refusal of truncated input,
  the causal merge (a release exported before its allocation, per-thread
  order, unlogged objects, an impossible cycle), slot reuse, the encoding,
  and nine decision cases on fixed measurements.
- The advisor first ignored a failing benchmark: LuaJIT's popen close does
  not report exit status, so a stale binary produced no rows and the run
  abstained as if that were a finding. It now fails on a nonzero status or
  an empty round.
- `./test` exports a recording and advises on it with both languages'
  replays, requiring a decision and a recording cost but no particular
  outcome.

First outcomes, x86-64 Linux, fixture recordings validated on a recording
with another seed, three rounds of two passes:

| Trace | Language | Outcome | Chosen ratio | Held-out ratio | Recording cost |
|---|---|---|---:|---:|---:|
| uniform | Zig | stay native (best within budget 0.94) | | | 32 ns/op (4.6 times) |
| uniform | Rust | recommend powcap | 3.68 | 3.93 | 35 ns/op (2.0 times) |
| phase | Rust | recommend powcap | 2.35 | 2.39 | 43 ns/op (1.9 times) |

quarter64 was faster for Rust (about 5 times) but held more idle memory
than the default budget, a quarter of the recorded live peak.

Open: for Zig quarter64 on uniform, program replay gives 0.97 against
SmpAllocator where the fixture benchmark gives 1.15 on the same sequence.
Cycles per operation in program replay favor quarter64 by about 6%, and
repeated identical runs varied 10 to 25% while the host carried a load
average near 20 (another process on 27 cores, including the pinned CPU's
SMT sibling). Re-measure on a quiet host before drawing conclusions from
Zig ratios near 1.

Follow-up on the Zig discrepancy: it is a harness effect, not host noise.
On the quiet M4 Max the fixture benchmark gives Zig quarter64 0.78 of
SmpAllocator's speed and program replay 0.65; on Linux 1.15 and 0.97.
Measured on Linux with user cycles (no kernel time or page faults in
either): quarter64 executes 12.7 more instructions per operation than
SmpAllocator in both harnesses, yet costs 5.7 fewer cycles in the fixture
benchmark and 1.1 more in program replay. Hit rates match, and neither
touching both ends of each block nor hoisting the allocator out of the
replay loop changed it. Near-1 Zig ratios therefore depend on what the
replay does around each call; the large Rust gains hold in both.

### Harness sensitivity, resolved in part (Linux, 19a3046 and after)

`bench/harness-agreement` replays the same fixture steps through the
fixture benchmark and through program replay and compares each subject's
ratio against its language's control. Hardware counters on Zen 2 for Zig
quarter64 against SmpAllocator on uniform-211, per fixture step:

| | fixture smp | fixture quarter64 | program smp | program quarter64 |
|---|---:|---:|---:|---:|
| cycles, byte marker | 74.9 | 63.4 | 94.5 | 89.0 |
| failed store-to-load forwards, byte marker | 0.57 | 0.78 | 0.08 | 2.68 |
| cycles, word marker | | | 69.5 | 71.6 |
| failed forwards, word marker | | | 0.42 | 0.18 |

One cause was the replay itself: program replay marked each block with one
byte, and the cache's free list keeps its link in the block's first word,
so reusing a block made an 8-byte load overlap an in-flight 1-byte store.
Both program replays now write a word (a byte only for blocks shorter than
a word), as programs usually write a pointer-sized field first. The change
moved SmpAllocator's cost too (94.5 to 69.5 cycles per step): what a replay
writes into blocks changes allocator costs by up to a third, because
allocators keep their metadata in freed blocks.

The rest is not one mechanism. With word markers in both harnesses, and
with the fixture harness's second stamp at the block's end removed as a
control, program replay still rates every Zig caching policy 0.80 to 0.88
of the fixture ratio, while the pass-through pool (0.99 to 1.01) and libc
(0.90 to 0.95) agree. Rust mostly agrees (0.91 to 0.98) except on the phase
trace (powcap 0.68, quarter64 1.11). Results: `bench/results/harness-agreement/`.

Consequence: a Zig cache ratio from program replay can understate the
cache by up to 20%; Rust ratios can err about 10% either way on
phase-like work. Recommendations within those margins of the runner-up
are not settled by replay alone; running the program itself is.
