# Representative applications

We recorded all six workloads with `apps/record` on x86-64 Linux under
the malloc interposer and replayed them on Linux and ARM64 macOS. The
flake pins the applications and external inputs. The Zig test workload
also uses this repository's library source.

**Keep the shipped allocator for rustfmt and the recorded ripgrep
searches.** Neither application saved CPU consistently across inputs.
Rustfmt's predicted savings of 1.5% on Linux and 5.8% on macOS did
not appear in the [rebuilt formatter](#running-rustfmt-with-the-recommended-caches).
In the Zig compiler, SmpAllocator lowered peak memory on both hosts
but cost CPU on Linux.

| Application | Kind | Chosen on | Held out | Current allocator |
|---|---|---|---|---|
| ripgrep 16.0.0 | Rust, 12 search threads | `fetchFromGitHub` over the nixpkgs tree (56,029 files) | `pub fn \w+\(` over Zig's library tree (19,516 files) | System (glibc malloc) |
| rustfmt 1.10.0 (Rust 1.99.1) | Rust, single-threaded | `--check` of the Rust standard library's `core` | `--check` of `alloc` | System (glibc malloc) |
| Zig 0.17.1 compiler | Zig, multi-threaded | `zig test --test-no-exec` of this project's library, cold cache | `zig build-exe` of `lib/compiler/objcopy.zig`, cold cache | libc malloc (`c_allocator`) |

Rejected candidates: jaq bundles mimalloc and difftastic links jemalloc, so
neither allocates through the allocator the advisor would compare against.

## Recordings

| Recording | Events | Allocations | Reallocations | Threads | Cross-thread releases | Live peak |
|---|---:|---:|---:|---:|---:|---:|
| ripgrep-nixpkgs | 1,522,098 | 711,250 | 99,985 | 13 | 17,687 | 8.3 MiB |
| ripgrep-zig | 195,850 | 86,707 | 22,829 | 13 | 5,926 | 3.1 MiB |
| rustfmt-core | 28,551,914 | 13,412,033 | 1,727,903 | 1 | 0 | 262 MiB |
| rustfmt-alloc | 4,050,418 | 1,898,246 | 253,981 | 1 | 0 | 96 MiB |
| zig-tests | 19,190,800 | 9,541,896 | 112,801 | 64 (more shared the last lane) | 59,889 | 215 MiB |
| zig-objcopy | 19,164,601 | 9,545,526 | 112,259 | 64 (more shared the last lane) | 27,122 | 214 MiB |

No recording lost events, and none had untracked or unknown releases. The
Zig compiler used more than 64 threads, so later threads shared the last
lane (flagged). The counts above come from the TSA1 files used for
replay. Counting events by operation confirmed the totals in all six
headers. None contained phase markers. An analysis of bulk release at
actual scope boundaries would need a new recording with markers.

## What recording cost

Process CPU time (task-clock, all threads), median of three runs:

| Workload | Without | Recorded | Factor |
|---|---:|---:|---:|
| ripgrep-nixpkgs | 2,547 ms | 3,481 ms | 1.37 |
| ripgrep-zig | 541 ms | 884 ms | 1.63 |
| rustfmt-core | 3,181 ms | 6,181 ms | 1.94 |
| rustfmt-alloc | 890 ms | 1,440 ms | 1.62 |
| zig-tests | 5,873 ms | 21,121 ms | 3.60 |
| zig-objcopy | 5,800 ms | 19,308 ms | 3.33 |

The Zig compiler's cost is the cross-core cache-line traffic measured
earlier (`analyzer.md`); the young-block table idea in PLAN.md targets it.

## Converter fix found here

The first conversions dropped up to 1% of events as "impossible
orderings". The cause was the merge, not the recordings: a release by
another thread could be placed before the owner's own later reallocation
of the same object, stranding it. A release now waits for every
reallocation of its object; all six recordings merge with nothing
dropped (test: "a release from another thread waits for the owner's
reallocations").

## Advisor results at b8b539

`apps/advise RECORDINGS OUT 5 2`: five rounds of two timed passes; chosen
on the first input of each pair, validated on the held-out one. Ratios are
per-operation CPU against the program's current allocator; above 1 is
cheaper. Reports: `apps/results/{linux-amd64,macos-arm64}-b8b539/`.

| Application | Linux x86-64 | macOS ARM64 (M4 Max) |
|---|---|---|
| ripgrep (System) | recommend quartercap: 1.35 chosen, 1.48 held out; 1.9 MiB idle | recommend powcap: 1.81 chosen, 1.66 held out; 1.7 MiB idle |
| rustfmt (System) | recommend quartercap: 1.12, 1.09; 445 KiB idle | recommend powcap: 1.39, 1.47; 223 KiB idle |
| Zig compiler (libc malloc) | abstain: last_block's median is 1.17 but one round is 0.86 | recommend pow64: 1.34, 1.34; 15.5 MiB idle. But SmpAllocator alone is 1.90 |

Recording cost in the replay, per operation: Linux 36, 70 and 38 ns
(2.6, 4.5 and 3.7 times the allocator alone); macOS 13.5, 22.9 and 13.0 ns
(1.8, 3.3 and 2.3 times).

Linux ran under a load average near 18 from unrelated work; its Zig
compiler rounds ranged from 0.86 to 1.55, and abstaining was the right
call (a quieter rerun below puts last_block at 0.84). The Mac's affinity is
unenforced.

Both Rust applications used less CPU per operation in replay, consistent
with the synthetic fixtures. The Zig compiler result exposed two problems:

1. **The advisor compared only against the program's own allocator.**
   On the Mac it recommended pow64 (1.34) while plain SmpAllocator, a
   one-line change to the program, was 1.90. Advice that misses a better
   standard allocator is wrong advice.
2. **Zig's pass-through path costs more than its backing.** The `native`
   policy forwards every request, yet it ran at 0.89 against libc on Linux
   where SmpAllocator, its own backing, ran at 1.10.

### Pass-through overhead (Linux, quieter host, 3 rounds of 1 pass)

The same Zig compiler program, replayed with its 64 recorded threads'
caches and again with every operation on one cache:

| Subject | 64 caches | 1 cache | ns per operation (1 cache) |
|---|---:|---:|---:|
| smp | 1.10 | 1.11 | 12.6 |
| powcap | 1.01 | 1.03 | 13.5 |
| c | 1.00 | 1.00 | 13.9 |
| native | 0.89 | 0.89 | 15.6 |
| last_block | 0.84 | 0.86 | 16.3 |

Interleaving 64 caches on one core is not the cause. The pass-through
layer itself costs about 3 ns per operation (24%) over SmpAllocator. A
profile puts the samples in `Cache.alloc`'s prologue and epilogue (it saves
six registers because the same function holds the cached paths) and in the
second indirect call. The owner check is a TLS load on Linux, but on macOS
`Thread.getCurrentId` calls `pthread_threadid_np` on every allocation and
release, which fits the larger gap there (native 1.26 against SmpAllocator's
1.90). Rust's caches need no runtime owner check, and Rust's pass-through
matched System (0.99 for rustfmt).

### Pass-through fix

`bench/pass-through TRACE [ROUNDS]` replays a recording through each
language's backing allocator alone and through a pool with the native
policy, alternating; CPU per operation, medians of 5 rounds, on the
rustfmt-alloc recording (single-threaded):

| Change | Linux Zig | macOS Zig | Linux Rust | macOS Rust |
|---|---:|---:|---:|---:|
| before | 1.16 (23.3 against 20.0 ns) | 1.40 (8.9 against 6.3 ns) | 1.06 | 1.07 |
| class first, owner check skipped where both branches agree | 1.17 | not measured alone | | |
| and owner identity from a thread-local address | 1.14 (22.4 against 19.6 ns) | 1.15 (7.8 against 6.7 ns) | 1.08 | 1.07 |

On macOS, `Thread.getCurrentId` (a `pthread_threadid_np` call on every
allocation and release) was most of the gap. What remains on both hosts is
structural: Zig's `Pool` holds its backing as a type-erased `Allocator`, so
a pass-through makes two indirect calls, where Rust's generic pool calls its
backing directly. Mutation check: with every thread reported as the owner,
"another thread's release bypasses the owner's idle blocks" fails.

## Advisor results at ebe317

After the standard-allocator, pass-through and replay-marker changes.
Reports: `apps/results/{linux-amd64,macos-arm64}-ebe317/` (the 19a304
reports are the same runs before the marker change).

| Application | Linux x86-64 | macOS ARM64 |
|---|---|---|
| ripgrep (System) | recommend powcap: 1.31 chosen, 1.43 held out; 1.7 MiB idle | recommend quartercap: 1.68, 1.57; 1.9 MiB idle |
| rustfmt (System) | recommend quartercap: 1.10, 1.09; 445 KiB idle | recommend powcap: 1.37, 1.43; 223 KiB idle |
| Zig compiler (libc malloc) | switch to SmpAllocator: 1.11, 1.10 | switch to SmpAllocator: 1.86, 1.85 |

powcap and quartercap trade places between runs and hosts. Replay alone
does little to distinguish them on either Rust application. For the Zig
compiler the best policy trails SmpAllocator (Linux
1.04 against 1.11; macOS 1.57 against 1.86), a margin inside the replay's
harness sensitivity for Zig caches (up to 20% on Linux, 26% on macOS;
`bench/results/harness-agreement/`). apps/ground-truth checks the
recommendation against the compiler itself.

## Ground truth: the Zig compiler with SmpAllocator

`nix/ground-truth.nix` rebuilds the pinned Zig 0.17.1 compiler from source
with one change: SmpAllocator where it used libc's malloc. `apps/ground-truth`
runs the two recorded workloads with each build, alternating, five runs
each; CPU is user plus system time of the whole process tree.

| Host | Workload | CPU, libc malloc | CPU, SmpAllocator | Peak RSS, SmpAllocator |
|---|---|---:|---:|---:|
| Linux | zig-tests | 5.65 s | 5.86 s | 0.84 of libc's |
| Linux | zig-objcopy | 5.69 s | 5.81 s | 0.83 |
| macOS | zig-tests | 2.89 s | 2.89 s | 0.94 |
| macOS | zig-objcopy | 2.90 s | 2.88 s | 0.92 |

In the [Linux runs](../../apps/results/ground-truth-linux-amd64-098453/ground-truth.csv),
the compiler spent 2 to 4% more CPU with SmpAllocator. Median user time
fell on both inputs, but system time rose from 0.85 to 1.08 s on tests
and from 0.78 to 0.96 s on objcopy. Warm replay missed that cost.
Peak RSS fell by 16 to 17%.

The [macOS runs at r40-51a873](../../apps/results/ground-truth-macos-arm64-51a873/zig.csv)
repeated the [earlier comparison](../../apps/results/ground-truth-macos-arm64-098453/summary.txt)
with fresh caches and retained all 20 samples. CPU medians differed by
at most 0.02 s. Peak RSS fell by 5.6% on tests and 8.5% on objcopy.

**The compiler workloads use different backends.** Adding
`--show-builtin` to both pinned Zig 0.17.1 commands in `apps/ground-truth`
gave the following `zig_backend` values for both inputs.

| Host | Default | `-fllvm` | `-fno-llvm` |
|---|---|---|---|
| Linux x86-64 | stage2_x86_64 | stage2_llvm | stage2_x86_64 |
| macOS ARM64 | stage2_llvm | stage2_llvm | stage2_aarch64 |

The Linux trace misses the Mac's LLVM workload. Changing the Zig
allocator also leaves LLVM's own C++ allocations outside the change.
Use the measured compiler runs above for macOS. We excluded the Linux
compiler trace from whole-program CPU estimates on the Mac.

Lesson, now in the decision rule: a per-operation ratio says nothing about
the program unless allocation is a large part of its CPU. The Zig
compiler's 19 million recorded operations at about 1.4 ns saved each come
to about 0.5% of its 5.9 s, below run-to-run noise. Given the program's
measured CPU (`--program-cpu-ms`, which apps/advise takes from
apps/record), the advisor now stays native unless the estimated saving is
at least 1% of the program's CPU (`--min-saving`), and it reports the
estimate either way.

## Running ripgrep with powcap

`nix/ground-truth-ripgrep.nix` rebuilds the pinned ripgrep with
`ThreadCached::new(&System, Policy::POWCAP)` as its global allocator.
Ripgrep's own tests passed with it, including 494 tests on the Mac.
The table gives medians of nine runs per build and input. The two builds
ran in reverse order on every other run. CPU includes user and system
time. Peak RSS is relative to System on the same host.

| Host | Threads | Workload | CPU, System | CPU, powcap | Peak RSS, powcap |
|---|---:|---|---:|---:|---:|
| Linux | 12 | ripgrep-nixpkgs | 2.49 s | 2.49 s | 1.10 |
| Linux | 12 | ripgrep-zig | 0.51 s | 0.52 s | 1.20 |
| macOS | 12 | ripgrep-nixpkgs | 4.58 s | 4.55 s | 1.01 |
| macOS | 12 | ripgrep-zig | 1.02 s | 1.01 s | 0.96 |
| macOS | 1 | ripgrep-nixpkgs | 1.73 s | 1.69 s | 1.00 |
| macOS | 1 | ripgrep-zig | 0.25 s | 0.25 s | 1.00 |

The recorded workload used 12 search threads. On
[Linux](../../apps/results/ground-truth-linux-amd64-862d9f/ground-truth.csv)
peak RSS rose by 10 to 20% with no CPU benefit. The first shipped runs
used 6.30 and 1.17 s of CPU. All runs count toward the medians. On
[macOS](../../apps/results/ground-truth-macos-arm64-51a873/ground-truth.csv)
median CPU fell by 0.66% and 0.98%. The paired differences went both ways
on each input. System time dominated. Its medians for the shipped build
were 4.24 s on nixpkgs and 0.97 s on the Zig search.

The [one-thread control](../../apps/results/ground-truth-macos-arm64-51a873/ripgrep-j1.csv)
changed only `-j 12` to `-j 1`. Its 2.3% median CPU reduction on nixpkgs
did not carry over to the held-out Zig search. In separate untimed checks
on macOS, sorted per-file match counts agreed across both binaries and
both thread counts on each input.

## Advisor results with whole-program estimates (Linux, 862d9f)

Reports: `apps/results/linux-amd64-862d9f/`.

| Application | Outcome | Estimated saving of the program's CPU | Ground truth |
|---|---|---|---|
| ripgrep | stay native (quartercap 1.31 times cheaper per operation) | 0.3% (8 of 2547 ms) | CPU unchanged, memory +10 to 20% |
| rustfmt | recommend quarter64 (1.09 chosen, 1.06 held out) | 1.5% (48 of 3180 ms) | CPU +3.0% on core and +4.6% on alloc with one CPU allowed |
| Zig compiler | stay native (SmpAllocator 1.10 times cheaper per operation) | 0.4% (25 of 5873 ms) | CPU +2 to 4%, memory −17% |

## Whole-program estimates on ARM64 macOS at r40-51a873

The Linux interposer needs glibc. For the two Rust programs we replayed
the same Linux traces on macOS and supplied **macOS** CPU medians for
the matching uninstrumented workloads. These estimates assume similar
allocation counts and lifetimes across hosts. Neither trace measures that
assumption. The replay also serializes the recorded threads.

| Application | Replay result | Estimated CPU saving | Application check |
|---|---|---:|---|
| [ripgrep](../../apps/results/macos-arm64-51a873/ripgrep.txt) | stay native, powcap ratio 1.69 | 0.2% (11 of 4580 ms) | Both median differences below 1% at 12 threads |
| [rustfmt](../../apps/results/macos-arm64-51a873/rustfmt.txt) | recommend quartercap, 1.35 chosen and 1.41 held out, 445 KiB peak idle | 5.8% (70 of 1210 ms) | Median CPU +2.3% on core and unchanged on alloc |
| Zig compiler | omit estimate due to backend mismatch | unknown | SmpAllocator lowered peak RSS with little CPU change |

To reproduce, run `apps/ground-truth OUT 9 ripgrep-nixpkgs ripgrep-zig`
and `apps/ground-truth OTHER_OUT 5 zig-tests zig-objcopy`. For rustfmt,
use the same pinned executable, Rust library sources and `--check
--edition 2024` arguments as `apps/record`. Check for formatting diffs
before accepting exit 1. The [five plain runs per input](../../apps/results/macos-arm64-51a873/rustfmt-plain.csv)
used GNU time's user plus system CPU, with medians of 1.21 s for core
and 0.29 s for alloc. Using the pinned LuaJIT, run `advisor/advise --lang
rust --native system --rounds 5 --passes 2 --program-cpu-ms MS --validate
HELD.tsa CHOSEN.tsa` for each pair. Use the shipped median for the chosen
input only. The [run notes](../../apps/results/macos-arm64-51a873/host.txt)
identify the traces and CPU inputs.

## Running rustfmt with the recommended caches

`apps/ground-truth-rustfmt NEW_OUTPUT_DIR 9` checks the formatter from
Rust 1.99.1. Both executables report `rustfmt 1.10.0`. The script runs
`nix build .#rustfmt-advised`, which also builds a Rust compiler on the
first run. That cost is outside the measurements.

### Which allocations reach the cache?

The pinned formatter imports Rust's allocation, zeroed allocation,
reallocation and release functions from `librustc_driver`. A Linux probe
with a global allocator in the executable counted hits, but
`LD_DEBUG=bindings` showed the driver still bound its own calls locally.
Mixing two allocators across that boundary could release blocks with the
wrong allocator.

[The Nix experiment](../../nix/ground-truth-rustfmt.nix) selects
`ThreadCached` over System in the driver itself and builds the formatter
against that toolchain. On Linux the executable and driver resolved
all four functions to the rebuilt driver. On macOS we checked the
executable's imports and the path to its driver with `nm -m` and `otool`.
On both hosts, disassembly showed all four functions using the same
`ThreadCached` instance. Each rebuild passed 243 upstream tests. Eight
upstream tests were marked ignored.

Before timing, the script compares all formatted files with
`--emit stdout`. It also requires `--check --edition 2024` to return 1
with the same nonempty formatting diff on each invocation. A missing
file can also return 1. The recorder now checks the diff and rejects
missing or invalid task-clock readings.

Only an extra untimed `--check` asks for the formatter thread's cache
counters. The verification files include those counters and SHA-256
hashes of both outputs. The comparisons within each host used the exact
bytes. Across hosts the shipped output hashes agreed after removing
the differing Nix source prefixes and terminal color escapes. Linux used
`TERM=xterm-256color` and macOS used `TERM=dumb`.

| Host | Policy | Cache hits on core | Cache hits on alloc | Peak idle bytes on core |
|---|---|---:|---:|---:|
| [Linux](../../apps/results/ground-truth-rustfmt-linux-amd64-fc6db9/verification.csv) | quarter64 | 9,757,208 | 1,573,713 | 6,070,784 |
| [macOS](../../apps/results/ground-truth-rustfmt-macos-arm64-fc6db9/verification.csv) | quartercap | 9,658,427 | 1,554,012 | 456,000 |

### Whole-program results at r44-fc6db9

The table gives medians of nine runs per build and input. Each pair
reversed the previous pair's order. CPU is the sum of GNU time's user
and system readings for each run. Percentages compare medians against
the shipped build on the same host. Positive values mean higher cost.

| Host and allowed CPU IDs | Input | Shipped CPU | Cached CPU | CPU change | Peak RSS change |
|---|---|---:|---:|---:|---:|
| [Linux, 16](../../apps/results/ground-truth-rustfmt-linux-amd64-fc6db9/ground-truth.csv) | core | 3.35 s | 3.45 s | +3.0% | +8.4% |
| Linux, 16 | alloc | 0.87 s | 0.91 s | +4.6% | +1.6% |
| [Linux, 16 through 27](../../apps/results/ground-truth-rustfmt-linux-amd64-fc6db9-12cpus/ground-truth.csv) | core | 3.24 s | 3.39 s | +4.6% | +8.6% |
| Linux, 16 through 27 | alloc | 0.87 s | 0.90 s | +3.4% | +2.4% |
| [macOS, unenforced](../../apps/results/ground-truth-rustfmt-macos-arm64-fc6db9/ground-truth.csv) | core | 1.28 s | 1.31 s | +2.3% | −2.4% |
| macOS, unenforced | alloc | 0.31 s | 0.31 s | 0% | −0.5% |

On Linux, quarter64 cost more CPU in every pair, both with
`PERFORMANCE_CPUS=16` and with `PERFORMANCE_CPUS=16-27`. Rustfmt
remained single-threaded. The machine also ran unrelated work.
On CPU 16 median system time rose from 0.45 to 0.52 s on core and
0.24 to 0.27 s on alloc. User time also rose.

[Five separate pairs per input](../../apps/results/ground-truth-rustfmt-linux-amd64-fc6db9/perf.csv) on CPU 16 used
`perf stat -x, -e instructions:u,minor-faults,major-faults` around the
same commands with the same order reversal and diff checks. The cached
build retired 6.8% more user instructions on core and 3.8% more on
alloc by median. Minor faults rose from 126,711 to 140,862 on core
and from 98,552 to 99,196 on alloc. No run had a major fault.

On macOS, quartercap used less CPU in one pair on each input. It tied
in three pairs on core and four on alloc at the timer's 0.01 s precision
per reading. Peak RSS fell in every pair.
The 5.8% estimate for core assumed that the Linux trace
transferred. This test measured the Mac application directly.

### What replay missed

The advisor estimated savings on core only. It used alloc to check
whether the selected policy also reduced CPU per operation there.
[The Rust replay](../../rust/bench/src/main.rs) gives each recorded
thread a direct `Cache`. The installed [global allocator](../../rust/thunderstralloc/src/global.rs)
looks up thread-local state, guards against reentry and calls a
type-erased backing allocator on a miss. Warm replay also omits process
startup and may incur different page faults. The measurements do not
isolate how much each difference contributed.

A cache hit shows reuse. The whole-program results show why hit counts
and peak idle bytes alone cannot predict CPU or peak resident memory.

## Comparing Rust allocation paths

**The allocation path changed the recommendation.** On the core trace,
direct cache calls saved CPU in every round on both hosts. Calling
`ThreadCached` with the same policy consumed that entire saving.
[The decision rule](../../advisor/decide.lua) gave `recommend` for
direct access and `stay-native` for `ThreadCached` when we supplied each
previously selected policy separately against its paired System control.
We kept the original CPU inputs (3180 ms on Linux and 1210 ms on macOS)
and thresholds. This checks those two policies only. The ordinary
advisor still measures direct calls and now says so in its report.

### Cost per operation

These are median **paired differences** in thread CPU nanoseconds per
operation. Positive numbers mean more CPU. Each column takes the median
after subtracting within rounds, so the columns need not add up.

| Host | Policy | Input | Direct minus System | ThreadCached minus direct | ThreadCached minus System |
|---|---|---|---:|---:|---:|
| [Linux, CPU 16](../../bench/results/rustfmt-paths/linux-amd64-1137bd/summary.csv) | quarter64 | core | −2.983 | +3.726 | +0.733 |
| Linux, CPU 16 | quarter64 | alloc | −1.589 | +3.657 | +1.994 |
| [Linux, CPUs 16 through 27](../../bench/results/rustfmt-paths/linux-amd64-1137bd-12cpus/summary.csv) | quarter64 | core | −2.657 | +3.644 | +0.987 |
| Linux, CPUs 16 through 27 | quarter64 | alloc | −1.541 | +3.672 | +2.107 |
| [macOS, unenforced](../../bench/results/rustfmt-paths/macos-arm64-1137bd/summary.csv) | quartercap | core | −2.868 | +3.248 | +0.392 |
| macOS, unenforced | quartercap | alloc | −3.253 | +3.473 | −0.154 |

Across 28,551,969 operations on core, switching from direct access to
`ThreadCached` cost 106 ms of CPU per pass on Linux with CPU 16 and
93 ms on macOS. The previously estimated savings were 48 and 70 ms.
On the held-out
alloc trace the Mac's small advantage over System varied in sign. The
[rebuilt formatter](#running-rustfmt-with-the-recommended-caches) also
showed no consistent CPU gain there.

### Which part costs CPU?

The [benchmark](../../rust/bench/src/program_paths.rs) measures five
paths in fresh processes. Each row of `samples.csv` contains both
timings and the cache counters collected after the last pass.

| Path | What it measures |
|---|---|
| `system` | The application's native System allocator through `GlobalAlloc` |
| `legacy` | The original advisor's direct cache over its counting wrapper with counting off |
| `direct` | A direct cache over System, now used in timed Rust policy replay |
| `shared` | A direct cache over the same type of pool and type-erased System backing used by `ThreadCached` |
| `threadcached` | Explicit `GlobalAlloc` calls on a static `ThreadCached` with one cache for the replay thread |

The old counting wrapper inherited Rust's default `realloc`, which
allocates, copies and frees when a resize passes through the cache.
System can resize in place. Replacing the wrapper with System in timed
replay **increased** the direct path's advantage. On core, the old path
cost 0.812 ns more per operation than direct on Linux and 0.251 ns more
on macOS. That comparison includes other differences in the wrapper.

The larger cost remained when the direct cache used the same backing
as `ThreadCached`. On core, `threadcached` cost 3.141 ns more than
`shared` on Linux and 3.170 ns more on macOS. That difference includes
dispatch, thread-local lookup and reentry checks. The comparison
cannot isolate the cost of thread-local access alone or reproduce the
formatter's other work and the way its driver links those calls.

### Reproduction at r47-1137bd

Run `bench/rustfmt-paths RECORDINGS_DIR NEW_OUTPUT_DIR` with
`rustfmt-core.tsa` and `rustfmt-alloc.tsa` from the original Linux
recording. The runner uses the advisor's converter and rejects incomplete
or multithreaded traces. Each input ends with 55 releases for blocks
still live in the recording. Each pass runs core first and then all
4,050,473 operations on alloc. The timer separates the inputs. Set
`PERFORMANCE_CPUS=16` or `PERFORMANCE_CPUS=16-27` on Linux. The replay
uses one thread in both cases. macOS affinity was unenforced.

For each policy, five rounds rotate each path through all five positions.
Each process runs one warm-up and two timed passes. CPU and operation
counts cover the timed passes. Cache counters include the warm-up.
The process uses the allocator explicitly so the harness's own allocations
stay outside the experiment. A fresh process prevents an earlier pool
binding from bypassing the thread cache.

All hosts used identical replay bytes. For each policy the four caching
paths agreed exactly on hits, misses, pass-throughs, blocks returned by
cache limits and peak idle bytes across all rounds. The
[Linux samples](../../bench/results/rustfmt-paths/linux-amd64-1137bd/samples.csv)
and [macOS samples](../../bench/results/rustfmt-paths/macos-arm64-1137bd/samples.csv)
also include the other host's policy as a control.

## Rust advisor results by interface

At `r53-6fbfae`, the advisor measured all nine policies both through a
direct cache and through the global allocator interface. Global replay
runs each policy, System and the recording control in separate processes
and rotates the order each round. All replays have the same 28,551,969
operations on core and 4,050,473 on alloc. The advisor chooses on core,
then checks a qualifying candidate on alloc. Each round has one warm-up
and two timed passes.

The table reports the top eligible policy's median ratio of System CPU
per operation to policy CPU per operation on core. Above 1 favors the
policy. Each cell links to the full report, including the range across
five rounds and each policy's peak idle bytes. A large median alone
cannot justify a recommendation. The advisor requires a median above
1.05, consistent wins and held-out confirmation.

| Host | Direct cache | ThreadCached |
|---|---|---|
| Linux, CPU 32 | [quartercap 1.23, recommend](../../apps/results/rust-advisor-linux-amd64-6fbfae/direct-32.txt) | [quarter64 0.95, stay native](../../apps/results/rust-advisor-linux-amd64-6fbfae/threadcached-32.txt) |
| Linux, CPUs 44 through 55 | [quartercap 1.17, recommend](../../apps/results/rust-advisor-linux-amd64-6fbfae/direct-44-55.txt) | [quarter64 0.99, stay native](../../apps/results/rust-advisor-linux-amd64-6fbfae/threadcached-44-55.txt) |
| macOS | [quarter64 1.39, recommend](../../apps/results/rust-advisor-macos-arm64-6fbfae/direct-unenforced.txt) | [powcap 1.02, stay native](../../apps/results/rust-advisor-macos-arm64-6fbfae/threadcached-unenforced.txt) |

The Linux runs used the same Threadripper 3990X as the earlier
experiments. The two affinity settings at `6fbfaef` ran concurrently
on disjoint CPU sets. Other work was active on the host. Allowing
12 CPUs still runs just one replay thread. macOS used an M4 Max with
affinity unenforced. On the Mac, direct `quarter64` scored 1.39 on
core, 1.46 on alloc, and projected 84 ms of CPU saved on core. The
same policy through `ThreadCached` scored 1.00 on core. The global
advisor kept System even after considering the other eight policies.

The [Linux results](../../apps/results/rust-advisor-linux-amd64-939a31/)
and [Mac results](../../apps/results/rust-advisor-macos-arm64-939a31/)
at `r51-939a31` used the older thread binding. On Linux CPU 16,
direct `quarter64` scored 1.22 by median but ranged from 0.70 to 1.53.
The advisor abstained. The runs on different CPU sets are separate
checks of the recommendation. We used the paired comparison below to
measure the effect of changing the binding.

### Checking the thread cache lifetime

The original implementation extended a borrow of the pool to the
thread's lifetime and aborted if the allocator was dropped after use.
A destructor cannot prevent a move. Now only `&'static ThreadCached`
implements `GlobalAlloc`. The thread cache borrows the pool directly.
Compile-fail tests reject a local binding and passing the allocator by
value. A separate test verifies that a second pool leaves the first
pool's cache untouched.

Eight pairs alternated the order of `939a31f` and `6fbfaef`. Each
process replayed the same program through `ThreadCached` with one
warm-up and two timed passes. Hits, misses, pass-throughs, releases
and peak idle bytes matched exactly across both builds for each policy.
The changes below are **new minus old thread CPU ns per operation**,
computed within each pair. Negative values favor the static borrow.

| Host and policy | Input | Median change | Range | Pairs using less CPU |
|---|---|---:|---:|---:|
| [Linux CPU 4](../../bench/results/rust-thread-binding/linux-amd64-6fbfae/samples.csv), quarter64 | core | +0.45 | −8.96 to +9.23 | 3/8 |
| Linux CPU 4, quarter64 | alloc | −0.53 | −5.12 to +4.69 | 4/8 |
| [macOS](../../bench/results/rust-thread-binding/macos-arm64-6fbfae/samples.csv), quartercap | core | −0.60 | −0.77 to −0.41 | 8/8 |
| macOS, quartercap | alloc | −0.70 | −0.98 to −0.38 | 8/8 |

The new binding reduced replay CPU consistently on macOS. Linux
measurements varied too widely to determine the direction. These
measurements cover the allocator calls. The whole-program formatter
comparison above used the earlier implementation.

### Reproducing the advisor and binding comparisons

Use `apps/record apps/recordings/linux-amd64` on Linux and copy the
two rustfmt recordings to any other replay host. The
[Linux](../../apps/results/rust-advisor-linux-amd64-6fbfae/host.txt) and
[macOS](../../apps/results/rust-advisor-macos-arm64-6fbfae/host.txt)
records include the input hashes. The CPU values below are from the
earlier uninstrumented core runs on each host. Measure your own program
with recording off for a new projection.

```sh
rec=apps/recordings/linux-amd64
lua="$(nix build --no-link --print-out-paths .#luajit)/bin/luajit"
bench="$(nix build --no-link --print-out-paths .#rust)/bin/thunderstralloc-bench"
cpu=3180  # Linux, or 1210 for the measured Mac
for path in threadcached direct; do
    "$lua" advisor/advise --bench "$bench" --lang rust --native system \
        --rust-path "$path" --rounds 5 --passes 2 --program-cpu-ms "$cpu" \
        --validate "$rec/rustfmt-alloc.tsa" "$rec/rustfmt-core.tsa"
done
```

On Linux prefix the advisor command with `taskset -c 32` or
`taskset -c 44-55` for the two measured CPU sets. To repeat the
binding comparison from a full clone, use the same `rec` and `lua`.
The Linux run used `taskset -c 4` on the benchmark command. For the
Mac use `policy=quartercap` without a CPU restriction.

```sh
work=$(mktemp -d "$rec/binding.XXXXXXXX")
"$lua" bench/rustfmt-paths.lua prepare "$rec/rustfmt-core.tsa" \
    "$rec/rustfmt-alloc.tsa" "$work/rustfmt.tsr"
policy=quarter64
for pair in 1 2 3 4 5 6 7 8; do
    order="939a31f 6fbfaef"
    if [ $((pair % 2)) = 0 ]; then order="6fbfaef 939a31f"; fi
    for rev in $order; do
        out=$(nix build --no-link --print-out-paths "git+file://$PWD?rev=$(git rev-parse "$rev")#rust")
        row=$("$out/bin/thunderstralloc-bench" program-path threadcached \
            "$policy" 2 "$work/rustfmt.tsr") || exit 1
        printf '%s,%s,%s\n' "$pair" "$rev" "$row"
    done
done
```
