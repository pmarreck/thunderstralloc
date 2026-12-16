# Thunderstralloc

## Implementation

- [ ] Build native Zig and Rust allocator APIs with shared behavioral tests, bounded class caches, single-block reuse and native controls (impact: 10, exposure: 10, upfront: 6, carrying: 4, id: 01a27d4b6f567dcda0d3228410b3bca7)
- [ ] Implement and qualify cross-thread frees before and after owner exit, large allocations, alignment, realloc growth, shrink and failure recovery (impact: 10, exposure: 10, upfront: 7, carrying: 4, id: 01a27d4b6f8a789f815b473f2c86d887)
- [ ] Implement full Fibonacci buddy splitting and coalescing as a controlled alternative and test conservation, fragmentation and reuse (impact: 5, exposure: 5, upfront: 6, carrying: 3, id: 01a27d4b6fbc770980d0ceb9cf1d99bd)
- [ ] Build an opt-in analysis FFI and demonstrate policy recommendations on representative workloads with held-out validation and native baselines on both architectures (impact: 10, exposure: 5, upfront: 7, carrying: 4, id: 01a27d4b6ff579c3a184b580e5a6ec54)
