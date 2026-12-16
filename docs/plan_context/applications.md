# Representative applications

Recorded with `apps/record` on x86-64 Linux under the malloc interposer;
advised with `apps/advise` on each host. Every program and input comes from
the flake's pinned nixpkgs revision, so a rerun records the same programs on
the same data.

| Application | Kind | Chosen on | Held out | Current allocator |
|---|---|---|---|---|
| ripgrep 16.0.0 | Rust, 12 search threads | `fetchFromGitHub` over the nixpkgs tree (56,029 files) | `pub fn \w+\(` over Zig's library tree (19,516 files) | System (glibc malloc) |
| rustfmt 1.99.1 | Rust, single-threaded | `--check` of the Rust standard library's `core` | `--check` of `alloc` | System (glibc malloc) |
| Zig 0.17.1 compiler | Zig, multi-threaded | `zig test --test-no-exec` of this project's library, cold cache | `zig build-exe` of `lib/compiler/objcopy.zig`, cold cache | libc malloc (`c_allocator`) |

Rejected candidates: jaq bundles mimalloc and difftastic links jemalloc, so
neither allocates through the allocator the advisor would compare against.

## Recordings

| Recording | Events | Allocations | Reallocations | Threads | Cross-thread releases | Live peak |
|---|---:|---:|---:|---:|---:|---:|
| ripgrep-nixpkgs | 1,522,152 | 711,280 | 99,985 | 13 | 18,138 | 8.5 MiB |
| ripgrep-zig | 195,851 | 86,707 | 22,829 | 13 | 5,926 | 3.1 MiB |
| rustfmt-core | 28,551,914 | 13,412,033 | 1,727,903 | 1 | 0 | 262 MiB |
| rustfmt-alloc | 4,050,418 | 1,898,246 | 253,981 | 1 | 0 | 96 MiB |
| zig-tests | 19,189,706 | 9,541,852 | 112,804 | 64 (more shared the last lane) | 58,755 | 215 MiB |
| zig-objcopy | 19,165,453 | 9,545,526 | 112,259 | 64 (more shared the last lane) | 27,122 | 214 MiB |

No recording lost events, and none had untracked or unknown releases. The
Zig compiler used more than 64 threads, so later threads shared the last
lane (flagged).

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

Both Rust applications benefit on both hosts, consistent with the
synthetic fixtures. The Zig compiler result exposed two problems:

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

powcap and quartercap trade places between runs and hosts; they are within
noise of each other on both Rust applications, and either is a sound
choice. For the Zig compiler the best policy trails SmpAllocator (Linux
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
| macOS | zig-tests | 2.95 s | 2.94 s | 0.94 |
| macOS | zig-objcopy | 2.93 s | 2.92 s | 0.94 |

The advice to switch, 1.11 (Linux) and 1.86 (macOS) times cheaper per
allocator operation, did not become a CPU saving: on Linux the program
spent 2 to 4% more, all of it in the kernel (system time 0.93 to 1.34 s
against 0.67 to 0.97 s), which the replay cannot see because it measures
warm passes after a warm-up. Memory fell by 16 to 17% on Linux and 6% on
macOS. On macOS the recording (made on Linux) may also not represent the
workload: there the compiler may build through LLVM, whose allocations
do not go through the Zig allocator. A check of that was cut short when
the Mac became unreachable.

Lesson, now in the decision rule: a per-operation ratio says nothing about
the program unless allocation is a large part of its CPU. The Zig
compiler's 19 million recorded operations at about 1.4 ns saved each come
to about 0.5% of its 5.9 s, below run-to-run noise. Given the program's
measured CPU (`--program-cpu-ms`, which apps/advise takes from
apps/record), the advisor now stays native unless the estimated saving is
at least 1% of the program's CPU (`--min-saving`), and it reports the
estimate either way.

## Ground truth: ripgrep with powcap (Linux, 862d9f)

`nix/ground-truth-ripgrep.nix` rebuilds the pinned ripgrep with
`ThreadCached::new(&System, Policy::POWCAP)` as its global allocator;
ripgrep's own test suite passes with it. Nine alternating runs each:

| Workload | CPU, System | CPU, powcap | Peak RSS, powcap |
|---|---:|---:|---:|
| ripgrep-nixpkgs | 2.49 s | 2.49 s | 1.10 of System's |
| ripgrep-zig | 0.51 s | 0.52 s | 1.20 |

No CPU change; the caches' idle blocks cost 10 to 20% more peak memory.
(One run of each shipped build read its files cold, at 6.3 and 1.2 s; the
medians are unaffected.)

## Advisor results with whole-program estimates (Linux, 862d9f)

Reports: `apps/results/linux-amd64-862d9f/`.

| Application | Outcome | Estimated saving of the program's CPU | Ground truth |
|---|---|---|---|
| ripgrep | stay native (quartercap 1.31 times cheaper per operation) | 0.3% (8 of 2547 ms) | CPU unchanged, memory +10 to 20% |
| rustfmt | recommend quarter64 (1.09 chosen, 1.06 held out) | 1.5% (48 of 3180 ms) | not measured: rustfmt is built from the Rust toolchain's source |
| Zig compiler | stay native (SmpAllocator 1.10 times cheaper per operation) | 0.4% (25 of 5873 ms) | CPU +2 to 4%, memory −17% |

Where ground truth exists, the advice now agrees with it. The macOS
reports at ebe317 predate the whole-program rule, and macOS has no
measured program CPU (apps/record runs on Linux); the Mac became
unreachable before ripgrep's ground truth could run there.

What this says about the project: on these three programs the
allocator's per-operation advantage, though real and reproducible, is too
small a share of the program to move its CPU by a measurable amount, and
the policy's idle blocks cost memory. Allocation-dominated programs are
where a policy can pay; the advisor now identifies them by the estimated
share rather than the per-operation ratio.
