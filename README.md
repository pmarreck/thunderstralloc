# Thunderstralloc

[![Mechatron Prime CI](https://img.shields.io/endpoint?url=https%3A%2F%2Fthelio-nixos.tail66c90.ts.net%2Fbadges%2Fthunderstralloc.json&style=for-the-badge)](https://thelio-nixos.tail66c90.ts.net/mechatron-prime/)

Thunderstralloc lets Zig and Rust workers reuse recently freed blocks
under a memory limit. Its offline advisor replays a recording of your
program and can check its recommendation on a second input. It may
suggest keeping your current allocator. You choose the policy. The
library doesn't switch policies at runtime.

**Results depend on the workload.** On an M4 Max, the same `quarter64`
policy used **6–7% less CPU** in Static Web Server and **80–85% more CPU**
in the JQL JSON processor, each compared with its shipped build.
The server used about the same CPU as mimalloc with **20% less peak
memory**. Linux showed no consistent CPU savings. See the
[application comparisons](#when-does-the-cache-pay-off) before switching.

**Research software under the [MIT license](LICENSE).** The code and
measurements are available here. There is no package release yet.

## Try the advisor

Use [Nix](https://nixos.org/) with flakes enabled. Run these commands from
the repository root. The complete suite also needs Bash and GNU `timeout`.

```sh
nix build
./test
```

This example records two bundled workloads through the Zig adapter, then
replays them through Rust's global allocator interface. The second input
checks the policy chosen on the first.

```sh
zig=$(nix build --no-link --print-out-paths .#zig)
lua="$(nix build --no-link --print-out-paths .#luajit)/bin/luajit"
mkdir -p apps/recordings
demo=$(mktemp -d apps/recordings/demo.XXXXXXXX)
"$zig/bin/thunderstralloc-bench-zig" record --export "$demo" \
    fixtures/traces/phase-211.bin fixtures/traces/phase-307.bin
"$lua" advisor/advise --lang rust --rust-path threadcached \
    --validate "$demo/phase-307.tsa" "$demo/phase-211.tsa"
```

Read a ratio of 1.25 as 1.25 ns of native CPU time for every 1 ns spent
with the policy. The report flags policies that exceed the idle memory
budget. The [decision rules](advisor/README.md#decision) explain when the
advisor recommends a policy, stays native or abstains.

## Performance

### When does the cache pay off?

**Serving static files on macOS was the clearest case.** We ran
Static Web Server 2.44.2 with eight persistent HTTP connections.
At both 8,000 and 80,000 requests, `ThreadCached` with `quarter64`
used less CPU than the shipped build in all 24 matched pairs across
two payload sizes. The [80,000-request run](apps/results/long-http-macos-arm64-2c29e6/summary.md)
shows the tradeoff on the M4 Max. Lower is better.

| Rust global allocator | 256 B CPU | 256 B peak RSS | 16 KiB CPU | 16 KiB peak RSS |
|---|---:|---:|---:|---:|
| Shipped | 3.164 s | 11.44 MiB | 3.594 s | 11.25 MiB |
| System | 3.189 s | 11.20 MiB | 3.629 s | 11.03 MiB |
| mimalloc | 2.968 s | 12.88 MiB | 3.379 s | 12.84 MiB |
| jemalloc | 3.023 s | 16.83 MiB | 3.428 s | 16.80 MiB |
| **quarter64** | **2.965 s** | **10.11 MiB** | **3.370 s** | **10.26 MiB** |
| powcap | 3.012 s | 10.09 MiB | 3.428 s | 10.23 MiB |

Each cell is a median over six fresh server processes. CPU sums user
and system time across server threads. Clients checked every response.
In that run, `quarter64` was within 0.4% of mimalloc on median paired CPU
with 20–21% lower peak RSS, about 2.6 MiB. Against jemalloc it used
1.7–1.9% less CPU and 39–40% less peak RSS. In the
[shorter run](apps/results/compare-macos-arm64-4b7928/summary.md), peak RSS rose 2.5–3.3%
against the shipped build. The [Linux run](apps/results/long-http-linux-amd64-2c29e6/summary.md)
didn't reproduce the CPU saving against that build.

**Would we switch by default?** No. Our target was at least 5% median
CPU savings and a win in every round against each of the four controls
on both inputs. Neither policy met it. On the Mac JQL workload,
`quarter64` used 80–85% more CPU than the shipped build.

One other result is worth testing in your application. In an exploratory
[redb experiment](apps/results/redb-ranges-macos-arm64-538ee4/summary.md) with eight readers
scanning 16 or 64 rows on the Mac, `quarter64` saved 5.1–5.2% CPU
and 8.4–8.5% peak RSS against System. It won all 12 CPU pairs against
System, 11 against mimalloc and six against jemalloc.
[Point lookups](apps/results/redb-macos-arm64-d6efa9/summary.md) showed no such CPU gain.

See [the application report](docs/plan_context/allocator-comparison.md)
for JSON projection, CSV joins, HTTP, database queries, parallel file
trees and a game simulation. It includes both hosts, every sample,
and a Linux check on mimalloc's use of transparent huge pages.

### What a worker can save

On the [phase workload](fixtures/README.md), 256 slots alternate between
small and large requests. The table shows median **CPU nanoseconds per
release and allocation** at `0303c5b`, across three seeds and three rounds.
Lower is better. The direct cache uses `quarter64`, with up to 64 idle
blocks per size class. Native means Rust `System` or Zig `SmpAllocator`.

| Host | Language | 1 worker native | 1 worker cached | 12 threads native | 12 threads cached |
|---|---|---:|---:|---:|---:|
| Linux x86-64 | Rust | 54.8 | 11.4 | 61.4 | 12.1 |
| Linux x86-64 | Zig | 17.5 | 14.8 | 70.6 | 17.2 |
| macOS ARM64 | Rust | 26.1 | 5.2 | 139.4 | 6.6 |
| macOS ARM64 | Zig | 6.9 | 8.0 | 18.2 | 11.9 |

A single Zig worker on macOS used less CPU with its native allocator.
Memory matters too. After one pass, `quarter64` retained 3,723 KiB of
idle capacity per worker on this workload. A 16 KiB per-class limit
(`quartercap`) reduced that to 159 KiB. See the full results for all ten
workloads on the [Threadripper 3990X](bench/results/linux-amd64-0303c5b/summary.md)
and [M4 Max](bench/results/macos-arm64-0303c5b/summary.md).

### What changes when another thread frees the block?

At 12 workers, **who can reuse the block matters**. When each Rust
worker passed all its 128-byte boxes to the next worker in a ring,
`ThreadCached` with `powcap` hit on every timed allocation. With six
producers and six dedicated consumers, the consumers kept the freed
blocks and the producers missed every time.

| 12 workers, 128-byte boxes | Linux System / cached CPU | macOS System / cached CPU |
|---|---:|---:|
| Ring | 1.83 | 2.23 |
| Dedicated producers and consumers | 0.78 | 0.87 |

Above 1 favors the cache. These are median paired batch CPU ratios
over six rounds, including box initialization, checks and release.
Including synchronization reduced the ring ratios to 1.19 and 1.06.
In ripgrep at 12 search threads, the cached build used 0.8–2.2% more
CPU on Linux and 0.2–1.9% less on macOS across two inputs. We'd
keep `System` for these searches.

See the [1–12 worker experiments](docs/plan_context/worker-scaling.md)
for Zig and Rust, separate-process controls, raw data, peak memory
and reproduction steps.

The advisor now [checks reuse on the freeing thread](advisor/README.md#worker-reuse)
before recommending a cache. In the [ripgrep replay](apps/results/worker-reuse-linux-amd64-409f92/ripgrep.txt),
at most 99.2% of eligible cross-thread releases on nixpkgs and 56.4%
on the held-out Zig tree had a matching later request with `powcap`.
Actual hits depend on cache capacity and eviction.

### What happened in rustfmt

**Measure the interface the program will actually use.** In a
[direct replay](apps/results/rust-advisor-macos-arm64-6fbfae/direct-unenforced.txt)
on the M4 Max at `6fbfaef`, Rust `quarter64` scored 1.39 on `core` and
1.46 on the held-out `alloc` input. Through
[`ThreadCached`](apps/results/rust-advisor-macos-arm64-6fbfae/threadcached-unenforced.txt)
the same policy scored 1.00 on `core`. The best global policy scored
1.02, inside the 5% noise band.

On Linux the best global policy scored
[0.95 on one CPU](apps/results/rust-advisor-linux-amd64-6fbfae/threadcached-32.txt)
and [0.99 with 12 CPUs available](apps/results/rust-advisor-linux-amd64-6fbfae/threadcached-44-55.txt).
All three global runs advised keeping `System`. Each used the same
single-thread Linux recordings, five rounds and two timed passes per round.

We also [rebuilt rustfmt](docs/plan_context/applications.md#running-rustfmt-with-the-recommended-caches)
at `fc6db94` with `ThreadCached` in its compiler driver. The table shows
median user plus system CPU for nine alternating pairs per input and
the change in peak resident memory relative to the shipped build. Both
builds produced identical formatted output on each host.

| Host and policy | Input | Shipped CPU | Cached CPU | Peak RSS change |
|---|---|---:|---:|---:|
| [Linux, one CPU](apps/results/ground-truth-rustfmt-linux-amd64-fc6db9/ground-truth.csv), `quarter64` | core | 3.35 s | 3.45 s | +8.4% |
| Linux, `quarter64` | alloc | 0.87 s | 0.91 s | +1.6% |
| [macOS](apps/results/ground-truth-rustfmt-macos-arm64-fc6db9/ground-truth.csv), `quartercap` | core | 1.28 s | 1.31 s | −2.4% |
| macOS, `quartercap` | alloc | 0.31 s | 0.31 s | −0.5% |

Across [rustfmt, ripgrep and the Zig compiler](docs/plan_context/applications.md),
none saved CPU consistently across inputs. The Zig compiler did use less
peak memory with `SmpAllocator` on both hosts. Check CPU, peak memory and
output in your own application before switching.

### Reproduce the measurements

- Run `bash apps/compare/run NEW_OUTPUT_DIR` for the five-program
  comparison. On Linux set `FIRST_CPU` to the start of 16 available CPUs.
  The [reproduction steps](docs/plan_context/allocator-comparison.md#reproduce-the-comparisons)
  include the longer HTTP run, redb queries and mimalloc controls.
- Run `bench/measure RESULTS_DIR` for the synthetic workloads, then
  `"$lua" bench/analyze.lua RESULTS_DIR > RESULTS_DIR/summary.md` with
  the LuaJIT path from the example. Set `THUNDERSTRALLOC_CPUS` to an
  available range of 12 CPUs on Linux.
- On Linux with glibc and access to `perf`, run
  `apps/record apps/recordings/linux-amd64` and then
  `apps/advise apps/recordings/linux-amd64 RESULTS_DIR 5 2`. Recordings
  are large and generated locally. See the
  [advisor comparison](docs/plan_context/applications.md#rust-advisor-results-by-interface)
  for CPU inputs, trace hashes and affinity.
- Run `apps/ground-truth-rustfmt NEW_OUTPUT_DIR 9` on x86-64 Linux or
  ARM64 macOS for the whole application. The first build includes a Rust
  compiler. `apps/ground-truth` covers ripgrep and the Zig compiler.

## Record your program

On Linux with glibc, the interposer forwards each call to glibc and
records the allocation events. Use a different input for validation.
`%p` expands to the process ID.

```sh
abi=$(nix build --no-link --print-out-paths .#abi)
LD_PRELOAD="$abi/lib/libthunderstralloc_preload.so" TSA_RECORD=run.%p.tsa your-program ...
```

You can also record inside the program with the
[Rust](rust/record/src/lib.rs) or [Zig](zig/record) adapter. The
[trace format](docs/TRACE_FORMAT.md) omits addresses and payload bytes.

| Program interface | Advisor options |
|---|---|
| Rust worker with its own `Cache` | `--lang rust --native system --rust-path direct` (Rust default) |
| Rust global allocator | `--lang rust --native system --rust-path threadcached` |
| Zig worker | `--lang zig --native smp` or `--lang zig --native c` |

Use the example above with your trace filenames. Add `--program-cpu-ms`
with the CPU milliseconds for the first input with recording off. The
advisor then requires an estimated saving of at least 1% of that CPU.
Global replay requires a single recorded thread in each input. Direct
replay models a cache per recorded thread but runs them serially, so
it misses concurrent contention.

## Using the allocator

A `Pool` fixes the backing allocator and policy. Each worker owns its
`Cache`. Any cache of the same pool may release a block, even after
the allocating worker exits. The [contract](docs/CONTRACT.md) covers
ownership, alignment and failure behavior in both languages.

Rust programs can also install a cache per thread. The static reference
ensures that the pool outlives every thread that uses it.

```rust
use std::alloc::System;
use thunderstralloc::{Policy, ThreadCached};

#[global_allocator]
static GLOBAL: &ThreadCached = &ThreadCached::new(&System, Policy::QUARTER64);
```

## Layout

| Path | Contents |
|---|---|
| [Zig](zig/) and [Rust](rust/) | Pools, caches, Fibonacci buddy backing, benchmarks and contract runners |
| [contract](contract/) | Shared scenarios and test vectors |
| [include](include/) and [abi](abi/) | Recorder C interface, external consumers and Linux interposer |
| [advisor](advisor/) | Trace conversion, replay programs and decision rules |
| [apps](apps/) | Recording and testing real applications |
| [bench](bench/) and [fixtures](fixtures/) | Measurement scripts, synthetic traces and results |
| [docs](docs/) | Contract, trace format and experiment notes |
