# Thunderstralloc

Bounded, worker-local allocation reuse for Zig and Rust. The advisor
estimates the CPU and memory tradeoffs from a recording of how your
program allocates.

Status: research code. Nothing here is published as a package yet.

## What is here

- **Allocator** (`zig/src`, `rust/thunderstralloc`): a `Pool` (a backing
  allocator plus a policy) and worker-local `Cache`s that keep idle blocks
  in size classes under per-class and per-cache limits. Policies range from
  pass-through (`native`) to quarter-spaced classes with byte caps. Any
  cache of a pool may release any block of it. Rust also has `ThreadCached`,
  a `GlobalAlloc` with one cache per thread. `FibBuddy` is a Fibonacci buddy
  allocator with real splitting and coalescing, usable as a backing.
  The contract both implementations honor is `docs/CONTRACT.md`.
- **Recorder** (`include/thunderstralloc_analysis.h`, `zig/analysis`): a
  versioned C interface that records allocation events into memory the
  host supplies, never allocating itself, and exports a trace that holds
  no addresses and no payload bytes (`docs/TRACE_FORMAT.md`).
- **Recording adapters**: `thunderstralloc-record` wraps any Rust
  `GlobalAlloc`; `zig/record` wraps any `std.mem.Allocator`; on Linux,
  `libthunderstralloc_preload.so` records unmodified programs by
  interposing malloc. The interposer only observes: every call goes to
  glibc unchanged.
- **Advisor** (`advisor/`): replays a recording through every policy and
  the program's current allocator on this host, chooses on one input,
  validates on a held-out one, and recommends a policy, stays native or
  abstains, with CPU ratios, idle-memory cost and what recording costs.

## Build and test

Nix is required.

```sh
nix build      # everything
./test         # the complete suite: unit tests, the shared contract in
               # both languages, the C interface consumers, the advisor
```

## Record and advise

```sh
nix build .#abi    # result/lib/libthunderstralloc_preload.so (Linux)
LD_PRELOAD=$PWD/result/lib/libthunderstralloc_preload.so TSA_RECORD=run.%p.tsa your-program ...
luajit advisor/advise --lang rust --native system --program-cpu-ms 2500 \
    --validate held-out.tsa run.1234.tsa
```

Or record from inside a Rust program:

```rust
#[global_allocator]
static GLOBAL: thunderstralloc_record::Recording<std::alloc::System> =
    thunderstralloc_record::Recording::new(std::alloc::System);
```

`--program-cpu-ms` is the CPU the program spent in the recorded run
without recording; with it, the advisor stays native unless the estimated
saving is at least 1% of the program.

`apps/record` and `apps/advise` run this experiment on pinned applications.
`apps/ground-truth` compares rebuilt versions of ripgrep and the Zig
compiler with the shipped binaries. To check rustfmt, run
`apps/ground-truth-rustfmt NEW_OUTPUT_DIR 9` on x86-64 Linux or ARM64
macOS. Its first Nix build includes the Rust compiler.

**Verify a recommendation in the application before switching.** None
of these three programs saved CPU consistently across inputs. Rustfmt
used more CPU in all 36 Linux pairs despite millions of cache hits. On
macOS its peak memory fell slightly without a clear CPU saving.
Replaying the same rustfmt operations through Rust's `ThreadCached`
eliminated the CPU advantage seen with direct `Cache` calls on the
input used to choose the policy. The Zig compiler used less peak memory
with SmpAllocator on both hosts. See the
[application results](docs/plan_context/applications.md) for measurements
and the limits of replaying Linux traces on macOS.

## Layout

| Path | Contents |
|---|---|
| `zig/`, `rust/` | The two implementations, their benchmarks and contract runners |
| `contract/` | Scenarios both implementations must pass |
| `include/`, `abi/` | The C interface and its external consumers |
| `advisor/` | Trace conversion, replay programs and the decision rule |
| `apps/` | Recording and advising on real applications |
| `bench/`, `fixtures/` | Measurement scripts, synthetic traces and results |
| `docs/` | Contract, trace format and working notes |
