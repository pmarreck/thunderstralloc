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
