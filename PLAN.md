# Thunderstralloc

Completed items retire to docs/PLAN_LOG.md. Kickoff acceptance criteria: docs/plan_context/kickoff.md.

## Implementation

- [ ] Build native Zig and Rust allocator APIs with shared behavioral tests, bounded class caches, single-block reuse and native controls (impact: 10, exposure: 10, upfront: 6, carrying: 4, context: docs/plan_context/kickoff.md, id: 01a27d4b6f567dcda0d3228410b3bca7)
	- [x] Zig and Rust pools and worker caches with class bins, per-class byte caps, an idle budget and a single recent block, built and tested through Nix (impact: 10, exposure: 10, upfront: 5, carrying: 3, done: 2026-12-16T00:40:34.166121812-05:00, commit: 9b3d497, id: 01a27d5de0d37bf59f545808f6894e45)
	- [x] Run shared contract scenarios through each public API with an independent conservation, nonoverlap and payload oracle (impact: 10, exposure: 10, upfront: 5, carrying: 3, id: 01a27d5de0d47b4c9998326f860ccbb5, done: 2026-12-16T00:57:15.676974244-05:00, commit: 06c0b65, context: docs/plan_context/contract-oracle.md)
	- [x] Add a Rust GlobalAlloc front end with per-thread caches for whole-program selection, safe under TLS teardown and reentry (impact: 10, exposure: 10, upfront: 6, carrying: 4, id: 01a27d5de0d57e1d865cd50ad1f26588, done: 2026-12-16T01:10:38.140611524-05:00, commit: 9f428e6, context: docs/plan_context/qualification.md)
	- [ ] Measure native controls: Zig SmpAllocator and c_allocator, Rust System, and the pass-through policy's own overhead (impact: 5, exposure: 10, upfront: 4, carrying: 3, id: 01a27d5de0d67ebfa2d7dcc4db4a07d6)
- [x] Implement and qualify cross-thread frees before and after owner exit, large allocations, alignment, realloc growth, shrink and failure recovery (impact: 10, exposure: 10, upfront: 7, carrying: 4, id: 01a27d4b6f8a789f815b473f2c86d887, done: 2026-12-16T01:05:55.337035056-05:00, commit: 35b3499, context: docs/plan_context/qualification.md)
	- [x] Test requests around allocator and page thresholds (4 KiB, 64 KiB, 128 KiB, 16 MiB) and over-alignment up to page size in both languages (impact: 10, exposure: 5, upfront: 4, carrying: 2, id: 01a27d5de0d87024a842debcf775dd26, done: 2026-12-16T01:05:54.990902669-05:00, commit: 35b3499, context: docs/plan_context/qualification.md)
	- [x] Race remote releases against owner teardown and against each other, with and without the owner alive (impact: 10, exposure: 5, upfront: 5, carrying: 3, id: 01a27d5de0d9720f82c63d91b7fcd7d9, done: 2026-12-16T01:05:55.068399238-05:00, commit: 35b3499, context: docs/plan_context/qualification.md)
	- [x] Verify retention bounds including metadata and large blocks: zero idle bytes and no resident large mappings after teardown (impact: 10, exposure: 5, upfront: 5, carrying: 3, id: 01a27d5de0da72c68756f5d4dd0976ef, done: 2026-12-16T01:05:55.172708354-05:00, commit: 35b3499, context: docs/plan_context/qualification.md)
	- [x] Cover realloc growth, shrink and failure across class, pass-through and alignment boundaries (impact: 10, exposure: 10, upfront: 3, carrying: 2, id: 01a27d5de0db736ca3522c0fae501a05, done: 2026-12-16T01:05:55.247463714-05:00, commit: 35b3499, context: docs/plan_context/qualification.md)
- [ ] Implement full Fibonacci buddy splitting and coalescing as a controlled alternative and test conservation, fragmentation and reuse (impact: 5, exposure: 5, upfront: 6, carrying: 3, id: 01a27d4b6fbc770980d0ceb9cf1d99bd)
- [ ] Build an opt-in analysis FFI and demonstrate policy recommendations on representative workloads with held-out validation and native baselines on both architectures (impact: 10, exposure: 5, upfront: 7, carrying: 4, id: 01a27d4b6ff579c3a184b580e5a6ec54)

## Ideas

- Cache over-aligned requests in per-alignment bins if workloads show frequent 64-byte or page-aligned churn (impact: 5, exposure: 5, upfront: 4, carrying: 3, id: 01a27d5de0dc7796b59ce1ff104e076a)
- Add an optional per-block capacity header to restore the study's cross-class slack rule for the single-block policy, if its hit-rate gain outweighs 16 bytes per block (impact: 5, exposure: 5, upfront: 5, carrying: 4, id: 01a27d5de0dd7cd7874f22ec03c69e97)
- Release idle blocks and retry once when the backing allocator fails, if memory-pressure workloads show cached capacity blocking allocation (impact: 5, exposure: 1, upfront: 3, carrying: 2, id: 01a27d5de0de7ebcbd005d0a2fa3c602)
- Run Miri on the Rust cache with a pinned nightly toolchain to check the intrusive list and pointer provenance (impact: 10, exposure: 1, upfront: 4, carrying: 3, id: 01a27d5de0e070a08657bc28c82c189c)
- Automate the cache mutation check as an on-demand script and run it before releases, if a cache change slips past the contract scenarios (impact: 5, exposure: 1, upfront: 3, carrying: 2, id: 01a27d6d296270f89f9372fb82e41160)
- Adopt the shared performance-profile engine for regression gates on the cache hot paths once the benchmark workloads settle, with bm and big_o cases for allocate and release (impact: 5, exposure: 5, upfront: 4, carrying: 3, id: 01a27d7967ed7e98ab99f3cdd9812db8)
