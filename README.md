# Thunderstralloc

[![Mechatron Prime CI](https://img.shields.io/endpoint?url=https%3A%2F%2Fthelio-nixos.tail66c90.ts.net%2Fbadges%2Fthunderstralloc.json&style=for-the-badge)](https://thelio-nixos.tail66c90.ts.net/mechatron-prime/)

Thunderstralloc lets Zig and Rust workers reuse recently freed blocks
under a memory limit. Its advisor replays a recording of your program,
tests the best eligible candidate on a second input, and can recommend keeping
the allocator you already use.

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
