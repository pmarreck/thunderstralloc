# Cache hit path cost

`bench/instructions` counts retired user-mode instructions per
release-and-allocate step on x86-64 Linux (one worker, pinned), including
the benchmark's own marker writes and checks. Differences between subjects
are the cost of the allocator path.

## Precomputed class tables (2026-12-16)

The first implementation recomputed class capacities several times per step
and dispatched on the spacing to find each class. Each pool now holds a
1,025-entry unit-to-class table, with a pass-through marker, and a
per-class size table. Behavior is unchanged: a test compares the table with
direct computation for every length up to 16 KiB and every preset.

| Trace | Subject | Before | After |
|---|---|---:|---:|
| fixed | Zig SmpAllocator (control) | 143.6 | 143.6 |
| fixed | Zig quarter64 | 239.6 | 168.6 |
| fixed | Rust System (control) | 149.3 | 149.2 |
| fixed | Rust quarter64 | 235.3 | 143.2 |
| log2048 | Zig SmpAllocator (control) | 144.3 | 144.3 |
| log2048 | Zig quarter64 | 267.6 | 174.2 |
| log2048 | Rust System (control) | 234.8 | 234.8 |
| log2048 | Rust quarter64 | 273.1 | 155.9 |

The CPU-time results in `bench/results/*-1a111d9` predate this change.
Zig's remaining gap to SmpAllocator on a hit is about 25 instructions: the
owner-thread check and the extra interface call.
