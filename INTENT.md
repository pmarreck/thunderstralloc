# Thunderstralloc

Give Zig and Rust applications a native way to reuse allocations under an
explicit memory budget. Help developers choose a policy by observing how
their own application allocates, resizes and releases memory.

## What success looks like

- Both native implementations honor the same documented ownership, alignment,
  failure and thread-lifetime contracts. A caller can keep its usual allocator.
- Applications can opt into a C analysis interface that records bounded
  workload statistics without collecting payloads. Recommendations explain
  CPU and memory tradeoffs and can favor the existing allocator or report
  insufficient evidence. Representativeness matters more than trace length.
- Reproducible tests cover cross-thread releases, worker exit, large and
  over-aligned requests, reallocation and actual Fibonacci buddy splitting
  and coalescing. Report performance on x86-64 Linux and ARM64 macOS against
  the matching language's normal allocator.

## Starting assumptions

Start with explicit allocator selection and an advisory analyzer. Avoid
global interposition, automatic live policy changes and an upstream
fibmalloc dependency. Treat policy defaults as hypotheses. A workload
that benefits from caching can still reject its retained memory cost.
