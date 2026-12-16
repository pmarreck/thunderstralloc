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
