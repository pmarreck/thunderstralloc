# What changes as workers share a heap?

Workers can reuse blocks that other workers allocated. The important
question is whether the **worker that frees a block will need that size
again**. In a ring, every worker both allocates and frees. With dedicated
producers and consumers, only consumers fill their caches.

We ran six rounds at 1, 2, 4, 8 and 12 workers on a Ryzen Threadripper
3990X running Linux and an M4 Max running macOS. The synthetic workloads
scale the number of operations with the worker count. We report the sum
of worker CPU time per completed operation. The ripgrep searches keep the
input fixed. These experiments measure CPU cost. They do not establish
throughput, latency or time spent asleep.

| Host | Medians and ranges | Same-worker rows | Handoff rows | ripgrep runs |
|---|---|---|---|---|
| Linux x86-64 | [Report](../../bench/results/worker-scaling/linux-amd64-c632b3/summary.md) | [CSV](../../bench/results/worker-scaling/linux-amd64-c632b3/fixtures.csv) | [CSV](../../bench/results/worker-scaling/linux-amd64-c632b3/handoff.csv) | [CSV](../../apps/results/ripgrep-scaling-linux-amd64-b4120a/samples.csv) |
| macOS ARM64 | [Report](../../bench/results/worker-scaling/macos-arm64-c632b3/summary.md) | [CSV](../../bench/results/worker-scaling/macos-arm64-c632b3/fixtures.csv) | [CSV](../../bench/results/worker-scaling/macos-arm64-c632b3/handoff.csv) | [CSV](../../apps/results/ripgrep-scaling-macos-arm64-b4120a/samples.csv) |

## When the freeing thread changes

We built the [same Rust workload](../../rust/bench/src/bin/handoff/mod.rs)
twice at `r61-c632b3`, installing either `System` or
`ThreadCached` with `powcap` as the global allocator. Workers fill
boxes in batches of 64, check their first and last words on receipt
and drop them. Two barriers separate allocation and release. Each
run at 12 workers completes 196,608 boxes after two warmup batches.

The table shows median **System CPU divided by cached CPU** across
six pairs at 12 workers. Values above 1 favor the cache. Batch CPU
includes initialization, checks and drops. Total worker CPU also
includes the mailbox locks, barriers and timing overhead. The latter
can dominate the cost of small boxes.

| Bytes | Who frees each batch | Hits | Linux batch | Linux total | macOS batch | macOS total |
|---:|---|---:|---:|---:|---:|---:|
| 128 | Same worker | 100% | 1.31 | 1.02 | 1.99 | 1.10 |
| 128 | Neighbor frees 4 of 64 | 100% | 1.26 | 0.98 | 2.00 | 1.05 |
| 128 | Neighbor frees all 64 | 100% | 1.83 | 1.19 | 2.23 | 1.06 |
| 128 | Dedicated consumer | 0% | 0.78 | 0.92 | 0.87 | 0.95 |
| 2,048 | Same worker | 25% | 2.05 | 1.28 | 2.07 | 1.43 |
| 2,048 | Neighbor frees 4 of 64 | 25% | 1.84 | 1.37 | 1.84 | 1.29 |
| 2,048 | Neighbor frees all 64 | 25% | 1.23 | 1.11 | 1.83 | 1.34 |
| 2,048 | Dedicated consumer | 0% | 0.96 | 0.99 | 0.98 | 0.99 |

For 128-byte boxes in the ring, the cache used less batch CPU in all
six pairs on both hosts. With dedicated consumers the cache used more in
every pair. For larger boxes the median was close to even with dedicated
consumers. The one-way case uses
six producer/consumer pairs and twice as many batches to keep the
number of boxes constant. Compare allocators within a row because
the one-way workers also execute twice as many barriers.

`powcap` keeps up to 64 blocks or 32 KiB per class per worker.
That holds a whole small batch or 16 of the larger boxes. At 12 workers
the balanced cases held 96 KiB or 384 KiB idle before trimming.
Dedicated consumers held 48 KiB or 192 KiB that the producers could
never draw from. Every cache reported zero idle bytes after trimming.
These capacities exclude metadata and live boxes.

## When workers keep their own blocks

For [phase and uniform](../../fixtures/README.md) each thread replays
its own trace. Each timed step releases a slot and allocates its
replacement. The tables in the reports compare native Rust `System`
and Zig `SmpAllocator` against direct caches, with Rust `ThreadCached`
called explicitly and Zig libc as additional controls.

Median CPU nanoseconds per phase step at `r61-c632b3` are below.
Each worker runs 24 passes of 16,384 events after two warmups. Rounds
cycle through seeds 211, 307 and 619 twice, reversing the order of
the two traces on the second cycle.

| Host and language | Allocator | 1 worker | 12 threads | 12 separate processes |
|---|---|---:|---:|---:|
| Linux Rust | System | 73.5 | 96.7 | 87.4 |
| Linux Rust | quarter64 | 12.0 | 13.5 | 13.6 |
| Linux Zig | SmpAllocator | 17.5 | 76.8 | 21.8 |
| Linux Zig | quarter64 | 15.8 | 22.7 | 18.1 |
| macOS Rust | System | 28.4 | 136.8 | 29.3 |
| macOS Rust | quarter64 | 5.5 | 8.4 | 5.7 |
| macOS Zig | SmpAllocator | 13.7 | 26.1 | 20.8 |
| macOS Zig | quarter64 | 5.9 | 10.4 | 7.8 |

The largest jumps for a shared process were Zig on Linux and Rust
on macOS. The process control gives each worker its own heap. These
processes launch in succession without a shared start gate, so their
work may only partly overlap. This comparison suggests sensitivity
to shared allocator state. Isolating a particular lock or cache line
would require a separate experiment.

The cache policy matters too. Across three seeds, Rust `quarter64`
missed at most 24 times in 393,216 phase steps per worker. The more
tightly capped `powcap` missed at least 75,336 times. At 12 threads
on Linux, the latter cost 128.3 ns per step against 96.7 ns for
`System`. Through the `ThreadCached` interface, `quarter64` cost
19.8 ns per step on Linux and 13.1 ns on macOS.

## What ripgrep did

The [earlier Linux recordings](applications.md#recordings) show all
13 lanes both allocating and releasing. A different thread freed
[17,687 of 710,863 blocks](../../apps/results/ripgrep-ownership-linux-amd64/nixpkgs.csv)
on nixpkgs (2.49%) and
[5,926 of 86,314](../../apps/results/ripgrep-ownership-linux-amd64/zig.csv)
on the Zig tree (6.87%). The sparse handoff case uses 6.25%.
It holds sizes and batch boundaries fixed. Per-thread totals alone
cannot tell us if a free precedes a matching allocation on that worker.

At `r57-b4120a` we compared the pinned ripgrep 16.0.0 against
[a build with global powcap](../../nix/ground-truth-ripgrep.nix).
We alternated allocator order in six pairs at each search thread count,
with recording off. GNU time reports user and system CPU to hundredths
of a second and peak resident memory. Each cell below is the median
paired change at `-j 12`. Positive values mean the cached build cost more.

| Input | Linux CPU | Linux peak RSS | macOS CPU | macOS peak RSS |
|---|---:|---:|---:|---:|
| Zig library | +2.20% | +8.0% | −1.89% | −1.1% |
| nixpkgs | +0.82% | +10.0% | −0.23% | +1.8% |

All 240 searches matched a single-thread reference after stripping
the store prefix and sorting filenames and counts outside the timed
region. The [Linux](../../apps/results/ripgrep-scaling-linux-amd64-b4120a/host.txt)
and [macOS](../../apps/results/ripgrep-scaling-macos-arm64-b4120a/host.txt)
hashes agreed. At 12 threads the cached build won one of six pairs
on each Linux input. On macOS it won five of six on Zig and three of
six on nixpkgs. Keep `System` for these searches. The earlier
[whole-program estimate](applications.md#advisor-results-with-whole-program-estimates-linux-862d9f)
put the potential CPU savings from `quartercap` at just 0.3% on Linux.

## Checking worker reuse in the advisor

The [advisor](../../advisor/README.md#worker-reuse) now checks the
best eligible cache against both recorded inputs. At `r69-409f92`,
a [Rust direct replay](../../apps/results/worker-reuse-linux-amd64-409f92/ripgrep.txt)
of the same Linux recordings ranked `powcap` first within the idle
budget. Here are the upper bounds on reuse with that policy.

| Search | Eligible requests with a possible match | Eligible transfers with a possible match | Transfers with no possible match |
|---|---:|---:|---:|
| nixpkgs | 733,561 / 771,049 | 17,239 / 17,385 (99.2%) | 146 |
| Zig library | 91,374 / 108,004 | 3,260 / 5,776 (56.4%) | 2,516 |

Even with unlimited space for each size class, 2,516 eligible transfers
on the Zig input could never supply a later allocation on the freeing
thread. This count excludes requests that bypass the cache and accounts
for resizes that change classes. The median CPU ratio on nixpkgs was
1.32 across five rounds, ranging from 0.92 to 1.64. The advisor abstained
because the cache lost a round. The [host record](../../apps/results/worker-reuse-linux-amd64-409f92/host.txt)
includes trace hashes and the earlier whole-program CPU measurement.

With the [Linux recordings](applications.md#recordings) available,
run the comparison from the repository root. For new recordings, use
the median uninstrumented CPU time in milliseconds from your own host.

```sh
lua="$(nix build --no-link --print-out-paths .#luajit)/bin/luajit"
rec=apps/recordings/linux-amd64
taskset -c 16 "$lua" advisor/advise --lang rust --rust-path direct \
    --rounds 5 --passes 2 --program-cpu-ms 2546.75 \
    --validate "$rec/ripgrep-zig.tsa" "$rec/ripgrep-nixpkgs.tsa"
```

## Reproduce and check

Run from the repository root with new output directories. On Linux
set `FIRST_CPU` to the start of 12 consecutive available logical CPUs.
For a run with N workers the Linux scheduler can use the first N of
these CPUs. Here the range started at CPU 16. macOS chose its own CPUs.

```sh
bash apps/ripgrep-scaling apps/results/new-search
bash bench/worker-scaling bench/results/new-workers
lua="$(nix build --no-link --print-out-paths .#luajit)/bin/luajit"
"$lua" bench/worker-scaling.lua bench/results/new-workers apps/results/new-search \
    > bench/results/new-workers/summary.md
```

To verify a published report, pass its two original directories to
[the analyzer](../../bench/worker-scaling.lua) and compare stdout with
`summary.md`. The analyzer checks every expected row, operation count,
cache counter and idle capacity before a successful exit. The medians
of paired ratios can differ from ratios of the column medians.

The [ownership counter](../../bench/worker-ownership.lua) runs separately
on a complete TSA1 file, for example
`"$lua" bench/worker-ownership.lua apps/recordings/linux-amd64/ripgrep-zig.tsa`.
See the [recording hashes](../../apps/results/macos-arm64-51a873/host.txt).
It counts final releases by original allocation owner, excluding
reallocations. It cannot reconstruct thread timing. The advisor's
global replay still requires single-thread traces.

Two measurement bugs surfaced during this work. The Rust fixture
driver reported zero hits and misses for `ThreadCached` because it
read the wrapper's default counters. It now reads the worker's own
timed deltas and compares them against the same direct policy in tests.
On macOS, the first use of a shared barrier could also leave a discarded
64-byte mutex allocation in a worker's cache. A separate probe found
21 such cases in 768 first uses and zero on reuse. The benchmark now
initializes synchronization before clearing the caches. A deterministic
test inserts a discarded allocation during setup. We reran the full
worker sweep on both hosts after fixing the setup order.
