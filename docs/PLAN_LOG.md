# PLAN log

Completed PLAN.md items retired by plan-retire, oldest retirement first.

## Retired 2026-12-16

- [x] [Implementation] Implement and qualify cross-thread frees before and after owner exit, large allocations, alignment, realloc growth, shrink and failure recovery (impact: 10, exposure: 10, upfront: 7, carrying: 4, id: 01a27d4b6f8a789f815b473f2c86d887, done: 2026-12-16T01:05:55.337035056-05:00, commit: 35b3499, context: docs/plan_context/qualification.md)
	- [x] Test requests around allocator and page thresholds (4 KiB, 64 KiB, 128 KiB, 16 MiB) and over-alignment up to page size in both languages (impact: 10, exposure: 5, upfront: 4, carrying: 2, id: 01a27d5de0d87024a842debcf775dd26, done: 2026-12-16T01:05:54.990902669-05:00, commit: 35b3499, context: docs/plan_context/qualification.md)
	- [x] Race remote releases against owner teardown and against each other, with and without the owner alive (impact: 10, exposure: 5, upfront: 5, carrying: 3, id: 01a27d5de0d9720f82c63d91b7fcd7d9, done: 2026-12-16T01:05:55.068399238-05:00, commit: 35b3499, context: docs/plan_context/qualification.md)
	- [x] Verify retention bounds including metadata and large blocks: zero idle bytes and no resident large mappings after teardown (impact: 10, exposure: 5, upfront: 5, carrying: 3, id: 01a27d5de0da72c68756f5d4dd0976ef, done: 2026-12-16T01:05:55.172708354-05:00, commit: 35b3499, context: docs/plan_context/qualification.md)
	- [x] Cover realloc growth, shrink and failure across class, pass-through and alignment boundaries (impact: 10, exposure: 10, upfront: 3, carrying: 2, id: 01a27d5de0db736ca3522c0fae501a05, done: 2026-12-16T01:05:55.247463714-05:00, commit: 35b3499, context: docs/plan_context/qualification.md)
