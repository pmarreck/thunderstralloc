# Policy measurements at 0303c5b

Full tables: `bench/results/linux-amd64-0303c5b/summary.md` (Ryzen
Threadripper 3990X, pinned) and `bench/results/macos-arm64-0303c5b/summary.md`
(Apple M4 Max, affinity unenforced). Method: 30 fixture traces, three seeds,
three rounds, thread CPU time per release-and-allocate step, paired ratios
against each language's native allocator (Zig SmpAllocator, Rust System).
Above 1 means cheaper than native. Descriptive medians with second and
eighth ordered ratios; not confidence intervals. These are synthetic traces:
they show behavior on known patterns, not application gains.

## Findings

- **Rust, one worker.** quarter64 is 2.0–5.5 times cheaper than System on
  eight of ten trace kinds on Linux and on all ten on macOS. On the two
  repeating single-size traces (fixed, near) on Linux, glibc's thread cache
  is as fast (0.96–0.97); last_block edges it (1.09–1.10).
- **Rust, twelve workers.** The same on Linux. On macOS the system
  allocator degrades under shared-heap concurrency and quarter64 reaches
  21 times (phase) and 36 times (uniform).
- **Zig, one worker.** On Linux quarter64 beats SmpAllocator by 1.08–1.21
  on all ten kinds after the class-table change (it lost on all ten before).
  On the M4 Max SmpAllocator is faster on every kind (quarter64 0.64–0.88):
  stay native there.
- **Zig, twelve workers.** On Linux quarter64 is 1.2–4.2 times cheaper
  except log1 (0.98). On the M4 Max results are mixed (0.72–1.91).
- **Byte caps trade CPU for memory.** quartercap gives up part of
  quarter64's gain where large classes churn (phase: 4.8 to 1.5 times in
  Rust on Linux) and keeps idle memory far lower (phase idle 159 KiB versus
  3,723 KiB for quarter64; see the memory tables).
- **The single recent block** helps only repeating single-size traces.
- **Threads versus processes.** Native costs that rise with twelve threads
  fall back for twelve separate processes, which points to shared-heap
  contention rather than the caches.
- **Fibonacci buddy backing.** Alone it costs 3 to 10 times native per
  step with one worker. Behind a fixed cache policy it is within a few
  percent for most traces with one worker. With twelve workers, caches over
  per-worker regions beat the same caches over SmpAllocator by up to 2
  times, but that comparison also changes locality: per-worker regions
  avoid shared-heap contention on misses. Separating the two needs a
  worker-local binary buddy control (PLAN idea).
- **Memory agreement.** Zig and Rust memory rows agree exactly on every
  trace and subject, and match the feasibility study where they overlap.

## The single recent block, same class only

The feasibility prototype's "last" reused one released block for any
request it fit with up to 1.5 times slack, because each test block carried
its own size. Zig's `Allocator.free` and Rust's `GlobalAlloc::dealloc`
hand back only the caller's size, so `last_block` here reuses the block
only within its class (power-of-two classes), where the capacity follows
from the size. On the fixture traces this costs no hits: near (192 to 256
bytes) falls in one 256-byte class, so near and fixed hit 100% and alt 0%,
in both languages, as the prototype's rule would. This rules out lost
hits as an explanation for differences from the prototype's near ratios
of 2.09 to 4.98. The cost of a hit through each interface still matters.

One worker, 48 passes, three seeds by three rounds. Each cell gives the
median paired ratio of control CPU to `last_block` CPU, with the second
and eighth ordered ratios in parentheses. Above 1 favors `last_block`.
The Linux run used r37-11342d and the macOS run used r40-51a873. Only
documentation and ignore rules changed between them.

| Host | Trace | Zig against SmpAllocator | Rust against System |
|---|---|---:|---:|
| Linux | near | 1.34 (1.28-1.36) | 1.05 (1.04-1.06) |
| Linux | fixed | 1.33 (1.31-1.34) | 1.07 (1.01-1.13) |
| Linux | alt | 0.73 (0.73-0.74) | 0.94 (0.94-0.96) |
| macOS | near | 1.30 (1.24-1.36) | 3.49 (3.34-3.60) |
| macOS | fixed | 1.27 (1.20-1.30) | 2.06 (2.05-2.14) |
| macOS | alt | 0.69 (0.68-0.75) | 0.73 (0.70-0.75) |

On macOS the Zig near ratio rose from 0.83 at 0303c5b to 1.30 after
e04e392 removed the libc thread-ID call. Every timed near and fixed
request hit, and every alt request missed in both languages. The three
seeds give distinct near traces but identical fixed and alt traces.
The [macOS samples](../../bench/results/last-block-macos-arm64-51a873/cpu.csv)
include every subject run by the two fixture benchmarks.
