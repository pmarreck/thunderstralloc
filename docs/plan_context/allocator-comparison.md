# Does the cache beat other allocators in complete programs?

On the M4 Max, `quarter64` reduced CPU against the original allocator
in Static Web Server and in a follow-up on redb range scans. **No policy
consistently beat the shipped build, System, mimalloc and jemalloc by
our 5% CPU target on both inputs.** Linux showed no comparable case
for switching. The control you use matters.

## CPU compared with the original build

Each cell shows the median paired change in user plus system CPU for
input 1 / input 2. Negative numbers mean less CPU with the cache.
The [input table](#inputs-and-correctness) describes both cases.

| Workload | Linux quarter64 | Linux powcap | macOS quarter64 | macOS powcap |
|---|---:|---:|---:|---:|
| JQL | +33.8% / +79.2% | +55.7% / +114.2% | +80.3% / +85.3% | +91.8% / +101.4% |
| Xan | +6.6% / +5.8% | +7.8% / +6.0% | +0.3% / −2.1% | +6.9% / −8.1% |
| Static Web Server, 8k | −4.2% / −5.1% | −5.8% / −2.0% | −6.8% / −6.9% | −5.3% / −6.1% |
| Static Web Server, 80k | +0.9% / +4.5% | +0.8% / +9.1% | −6.5% / −6.3% | −5.0% / −4.9% |
| Arena | +0.6% / −0.6% | +0.5% / −1.0% | +20.3% / +11.6% | +24.1% / +13.7% |
| Dust | −3.1% / −3.3% | −1.4% / −3.2% | −1.4% / −3.5% | −1.6% / −3.5% |
| redb point / 32 rows | +0.8% / +4.2% | +5.9% / −5.1% | −1.0% / −5.3% | −2.6% / −5.1% |
| redb 16 / 64 rows | −0.6% / +3.8% | −6.2% / +2.4% | −5.6% / −6.3% | −6.0% / −7.6% |

The slower JSON runs matter. JQL already uses mimalloc. On the Mac
the cache also cost more than explicit System on this workload,
48% more CPU with `quarter64` for either input. Dust's small CPU
savings sometimes came at a high memory cost. On Linux `powcap`
increased median peak RSS by 31.4% and 45.5% on the two trees.

## Results and raw samples

| Experiment | macOS ARM64 | Linux x86-64 | Linux with mimalloc THP off |
|---|---|---|---|
| Five programs, `r71-4b7928` | [Medians](../../apps/results/compare-macos-arm64-4b7928/summary.md) · [CSV](../../apps/results/compare-macos-arm64-4b7928/samples.csv) · [Host](../../apps/results/compare-macos-arm64-4b7928/host.txt) | [Medians](../../apps/results/compare-linux-amd64-4b7928/summary.md) · [CSV](../../apps/results/compare-linux-amd64-4b7928/samples.csv) · [Host](../../apps/results/compare-linux-amd64-4b7928/host.txt) | [Medians](../../apps/results/compare-no-thp-linux-amd64-a88799/summary.md) · [CSV](../../apps/results/compare-no-thp-linux-amd64-a88799/samples.csv) · [Host](../../apps/results/compare-no-thp-linux-amd64-a88799/host.txt) |
| Long HTTP, `r72-2c29e6` | [Medians](../../apps/results/long-http-macos-arm64-2c29e6/summary.md) · [CSV](../../apps/results/long-http-macos-arm64-2c29e6/samples.csv) · [Host](../../apps/results/long-http-macos-arm64-2c29e6/host.txt) | [Medians](../../apps/results/long-http-linux-amd64-2c29e6/summary.md) · [CSV](../../apps/results/long-http-linux-amd64-2c29e6/samples.csv) · [Host](../../apps/results/long-http-linux-amd64-2c29e6/host.txt) | [Medians](../../apps/results/long-http-no-thp-linux-amd64-a88799/summary.md) · [CSV](../../apps/results/long-http-no-thp-linux-amd64-a88799/samples.csv) · [Host](../../apps/results/long-http-no-thp-linux-amd64-a88799/host.txt) |
| redb, `r73-d6efa9` | [Medians](../../apps/results/redb-macos-arm64-d6efa9/summary.md) · [CSV](../../apps/results/redb-macos-arm64-d6efa9/samples.csv) · [Host](../../apps/results/redb-macos-arm64-d6efa9/host.txt) | [Medians](../../apps/results/redb-linux-amd64-d6efa9/summary.md) · [CSV](../../apps/results/redb-linux-amd64-d6efa9/samples.csv) · [Host](../../apps/results/redb-linux-amd64-d6efa9/host.txt) | [Medians](../../apps/results/redb-no-thp-linux-amd64-a88799/summary.md) · [CSV](../../apps/results/redb-no-thp-linux-amd64-a88799/samples.csv) · [Host](../../apps/results/redb-no-thp-linux-amd64-a88799/host.txt) |
| Extra scans, `r74-538ee4` | [Medians](../../apps/results/redb-ranges-macos-arm64-538ee4/summary.md) · [CSV](../../apps/results/redb-ranges-macos-arm64-538ee4/samples.csv) · [Host](../../apps/results/redb-ranges-macos-arm64-538ee4/host.txt) | [Medians](../../apps/results/redb-ranges-linux-amd64-538ee4/summary.md) · [CSV](../../apps/results/redb-ranges-linux-amd64-538ee4/samples.csv) · [Host](../../apps/results/redb-ranges-linux-amd64-538ee4/host.txt) | [Medians](../../apps/results/redb-ranges-no-thp-linux-amd64-a88799/summary.md) · [CSV](../../apps/results/redb-ranges-no-thp-linux-amd64-a88799/samples.csv) · [Host](../../apps/results/redb-ranges-no-thp-linux-amd64-a88799/host.txt) |

The 13 suites include 1,800 fresh processes, counting the extra redb
control below. The HTTP clients checked 19,008,000 responses in total.
The commit labels in the first column cover the two default runs.
The last column uses the later THP control at `r75-a88799`.

## HTTP on the M4 Max

The strongest result comes from the unmodified Static Web Server workload.
At 80,000 requests per process, `quarter64` beat the shipped build,
explicit System and jemalloc in all six pairs on both inputs. Against
mimalloc it won four of six on each. Peak memory depended on the control
and the length of the run.

| Requests | Body | CPU vs shipped | Peak RSS vs shipped | CPU vs mimalloc | Peak RSS vs mimalloc | CPU vs jemalloc | Peak RSS vs jemalloc |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 8,000 | 256 B | −6.8% | +2.5% | −1.3% | −20.9% | −3.2% | −39.2% |
| 8,000 | 16 KiB | −6.9% | +3.3% | −0.1% | −19.9% | −2.7% | −38.4% |
| 80,000 | 256 B | −6.5% | −11.7% | −0.3% | −21.4% | −1.9% | −39.9% |
| 80,000 | 16 KiB | −6.3% | −8.8% | −0.4% | −20.2% | −1.7% | −38.9% |

Most of the server's CPU time went to the kernel. On the 256-byte file
in the longer run, median user CPU fell from 606 to 432 ms with the
cache, while median system CPU moved from 2,555 to 2,532 ms. With
the larger file the user CPU figures were 677 and 486 ms, with system
CPU at 2,925 and 2,883 ms. These are separate medians. The allocator
has limited scope to reduce the overall cost when so much of the work
is outside the program's user code.

The Linux server gave a different answer. Against the shipped build,
`quarter64` used 0.9% and 4.5% **more** CPU in the longer run, winning
three and two of the six pairs. The result also varied between runs.

## Where range scans helped

On the M4 Max, `quarter64` used less CPU than the unmodified driver
and explicit System in every follow-up pair at 16 and 64 rows. Against
System it saved 5.1–5.2% CPU and 8.4–8.5% peak RSS. It won 11 of 12
CPU pairs against mimalloc, with 4% less peak RSS. Against jemalloc it
won six of 12 pairs and saved 25% peak RSS. The cache used about
8.2 MiB at peak on this small database.

On macOS, `powcap` used less CPU than explicit System in all 18 pairs
across three range widths. The median savings were 5.9% at 16 rows,
10.1% at 32 and 6.0% at 64. Peak RSS rose about 4%. Against jemalloc
the cache won 12 of the 18 pairs and saved 15% peak RSS. For point
lookups, median CPU moved by less than 3% against every control.
On Linux `powcap` lost some pairs to System at every width.

## Why Linux has another set of controls

The first Linux redb run showed high and variable kernel CPU in
mimalloc. Tracing a separate point lookup run showed a
`MADV_HUGEPAGE` request. Both the Linux transparent huge page (THP)
policy and its defragmentation policy were set to `madvise`.
We repeated each suite with THP disabled only for the mimalloc control.
The process-local setting leaves the host policy and JQL's shipped
allocator alone.

The table shows median **system CPU** in milliseconds for mimalloc.
The last two rows use the same binary. The first run predates the
driver change that added the two extra range widths.

| Linux redb | Point lookups | 32-row scans |
|---|---:|---:|
| Original defaults, `r73-d6efa9` | 307.8 | 304.6 |
| [Defaults repeated](../../apps/results/redb-linux-amd64-a88799/summary.md), `r75-a88799` | 24.3 | 49.6 |
| [THP disabled for mimalloc](../../apps/results/redb-no-thp-linux-amd64-a88799/samples.csv), `r75-a88799` | 9.0 | 6.0 |

The [repeat samples](../../apps/results/redb-linux-amd64-a88799/samples.csv) and
[host record](../../apps/results/redb-linux-amd64-a88799/host.txt) show the size of the
change even without tuning. The runs took place separately on a shared
host. The default results alone would overstate the evidence for an
advantage against mimalloc. None of the Linux suites met the CPU
criterion with either setting.

## What ran

All six executables run as separate processes. The [Nix definitions](../../nix/allocator-apps.nix)
build the packaged program first. They then use a common dependency graph
and release profile for five rebuilds with a Rust global allocator.

- **Shipped** keeps the original selection. JQL uses mimalloc 2.2.4.
  The remaining programs use Rust's default allocator on these targets.
  For the two local drivers this column is their unmodified build.
- **System** sets Rust's `std::alloc::System` explicitly. This controls
  for the rebuild itself, including dependencies and code layout.
- **mimalloc 3.3.2** and **jemalloc 5.4.0** use their Rust bindings.
  The latter links Nixpkgs' prefixed jemalloc. Each handles Rust global
  allocations. Native dependencies can still call libc directly.
- **quarter64** and **powcap** use [ThreadCached](../../rust/thunderstralloc/src/global.rs)
  over System. Each thread can keep up to 64 idle blocks per size class.
  `quarter64` has four classes per doubling above 64 bytes. `powcap`
  rounds to powers of two and limits each class to 32 KiB per thread.
  Both pass requests larger than 16 KiB to the backing allocator.

We chose the two policies before measuring. The advisor didn't select
them. We fixed the CPU criterion in advance. To qualify on one host,
the same policy must save at least 5% median paired CPU and use less CPU
in every round against **each** of the four controls on **both** inputs.
This is a decision rule for these runs. Peak RSS is a separate tradeoff.

### Inputs and correctness

| Program | Input 1 | Input 2 |
|---|---|---|
| JQL 8.1.2 | Project 45,000 nested product names | Project 30,000 product objects with more complex customer records |
| Xan 0.61.0 | Index 60,000 integer account IDs and join 650,000 sales | Index 300,000 longer account IDs and join 650,000 sales |
| Static Web Server 2.44.2 | 256-byte file | 16 KiB file |
| [Arena](../../apps/compare/arena/src/main.rs) | 11–21 steps per route | 31–61 steps per route |
| Dust 1.2.8 | Count files under the pinned nixpkgs source | Count files under Zig's library tree |
| [redb 4.4.0](../../apps/compare/accounts/src/main.rs) | Single account lookups | 32-row range scans |
| redb follow-up | 16-row range scans | 64-row range scans |

JQL parses and serializes JSON and uses Rayon for parallel projection.
Xan makes a single-threaded in-memory hash join. Dust constructs a file
tree with eight workers, including filesystem work.
The [input generator](../../apps/compare/inputs.lua)
writes reference output for JQL and Xan independently. Dust must return
a nonempty count and all builds must match the original output byte for
byte on that host. Dust counts a hard-linked file once by default.
Independent file counts on Linux found 56,029 and 19,516 regular files
but only 55,785 and 17,733 unique device/inode pairs. Dust reported
the unique counts there and the higher counts on macOS. All other
workloads had identical output digests across hosts.

The game and database workloads use local drivers. Arena is a seeded
tower defense simulation with eight concurrent battles of 60,000 waves
each. Every spawned invader must escape or be defeated. All eight scores
must match the reference build. It represents entity creation and removal
without rendering or player input.

The redb driver builds a 100,000-row B-tree in memory, commits it, then
runs eight concurrent readers. Each makes 16,384 queries in 256 read
transactions. A separate calculation in Lua sums the balances directly
and checks each reader's count and total. We added the two extra widths
after seeing the 32-row result on macOS. They form an exploratory
follow-up, separate from the original pair.

The [HTTP client](../../apps/compare/measure.c) uses eight persistent
loopback connections with one outstanding request on each. Each process
serves 8,000 requests. A follow-up increases that to 80,000 to reduce the
influence of startup. The client verifies the status, content length and
every response byte before requesting clean shutdown. The CSV records
the hash of the verified count and payload length. It records a hash of
stdout for other programs.

### How to read the numbers

We use `wait4` to collect child user plus system CPU across all threads,
including startup and shutdown. The test excludes the parent, HTTP
clients, input generation and external checks. Peak RSS covers the child
process, including live data, code, stacks and allocator overhead. Compare
within one host. The experiment measures CPU for a fixed amount of work.
Latency, maximum throughput and idle memory after a long run remain open.

Each round runs the six variants once. A balanced order puts each in
every position once and balances immediate predecessors across six
rounds. A paired change is `100 × (candidate / control − 1)` for the same
input and round. Reports take the median of the six changes and show
the full range. A ratio of column medians can differ. We retain every
round, including outliers.

On Linux the applications could use CPUs 16–23 and the HTTP client
24–31 on a Threadripper 3990X. Other work shared the host. On the M4 Max,
macOS scheduled the threads. Rayon used eight workers. Static Web Server
chose its own Tokio worker count from available parallelism.

## Reproduce the comparisons

From a clean checkout with Nix flakes and Bash, use fresh directories.
On Linux, set `FIRST_CPU` to the start of a range of 16 available
logical CPUs if 16–31 is unsuitable. The HTTP client needs loopback.
The first build compiles the upstream release programs and their
allocator variants. The ordinary test suite checks the measurement
tools and decision rules without building all of those applications.

```sh
bash apps/compare/run apps/results/local-main
bash apps/compare/run apps/results/local-http --long-http
bash apps/compare/run apps/results/local-db --redb
bash apps/compare/run apps/results/local-scans --redb-ranges
```

To repeat the Linux control, append `--no-thp` after the mode, using
`--all` for the first command and a new output directory in each case.
This sets `MIMALLOC_ALLOW_THP=0` for the mimalloc control alone. No
system settings change. All four Linux sensitivity runs use `r75-a88799`.

To regenerate a report, give the [analyzer](../../apps/compare/report.lua)
the CSV and the same mode and flags. For example, to check the longer
Mac server run against the published table, run

```sh
lua="$(nix build --no-link --print-out-paths .#luajit)/bin/luajit"
d=apps/results/long-http-macos-arm64-2c29e6
"$lua" apps/compare/report.lua "$d/samples.csv" --long-http | diff -u "$d/summary.md" -
```

The analyzer checks row counts, launch order, allocator names, positive
total CPU and RSS, and matching output digests within each input.
`host.txt` records the revision, system and affinity. The input numbers
refer to the table above.
