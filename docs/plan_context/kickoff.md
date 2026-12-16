# Kickoff requirements (2026-12-16)

The owner approved kickoff of native Zig and Rust implementations, analysis
through a C interface, and the follow-up tests in INTENT.md and PLAN.md.
This file keeps the acceptance criteria from that handoff with the plan.

## Starting evidence

A feasibility study measured prototype reuse layers over ordinary Zig and
Rust allocation on x86-64 Linux and ARM64 macOS. It covered same-worker,
16-byte-aligned requests from 16 B to 16 KiB only. Leading candidates:

- native (no reuse layer) as the control;
- one recently released block;
- four classes per doubling, up to 64 blocks per class (quarter64), or a
  16 KiB per-class byte cap (quartercap);
- power-of-two controls (pow1, pow64, powcap).

A separate review of an external Fibonacci allocator found these failure
cases to avoid: large freed mappings retained after worker exit; late
remote frees stranded until another worker adopted the dead owner's arena;
startup provisioning without a status; alignment prefix overhead; and an
incomplete C allocation interface for process-wide replacement.

## Acceptance criteria

- Test larger requests around allocator and page thresholds, over-alignment,
  failure-preserving reallocation, remote release after owner exit without
  starting another worker, and bounded retention including metadata and
  large blocks.
- Implement real Fibonacci splitting and merging, distinct from Fibonacci
  size spacing. Hold the cache policy fixed when isolating its contribution.
  Check conservation and nonoverlap independently of the implementation.
- Give the analyzer a versioned opt-in C interface. Observe actual sizes,
  concurrency, lifetimes, observed high-water marks, reallocations, thread
  transfers and phases. Bound overhead, avoid recursive allocation in
  instrumentation, and keep payload contents and raw pointers out of exported
  traces.
- Validate recommendations on held-out representative application work.
  Tests count only when representative. Report instrumentation cost,
  confidence, and an abstain or stay-native outcome. No automatic switching.
- Measure within-host CPU work, memory and cleanup separately on native
  x86-64 Linux and ARM64 macOS. Separate independent processes from
  shared-heap threads when results diverge. Never gate on wall-clock time.
- Bring clean, self-contained fixtures and methodology into this repository.
  Do not depend on the feasibility checkout or on the external allocator.

## Design decisions recorded at kickoff

- Remote releases never queue to an owner. Blocks come from a thread-safe
  backing allocator with capacities derived from the request, so any cache
  of the pool, or the pool itself, can release them immediately.
- The single-block policy reuses within one size class. The study's slack
  rule (capacity up to 1.5 times the request plus 31 bytes) needs a block's
  capacity at release, which native Zig and Rust interfaces do not supply.
  A per-block header could restore it at a memory cost; measure before
  adding one.
- Idle blocks are intrusive LIFO lists, so cache metadata is fixed in size.
  The study's arrays of block descriptors could occupy 48 KiB per worker.
