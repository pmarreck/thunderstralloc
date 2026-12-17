# In-memory redb with eight concurrent readers

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| accounts | 1 | shipped | 170.37 | 5.04 |
| accounts | 1 | system | 170.25 | 5.05 |
| accounts | 1 | mimalloc | 192.92 | 8.15 |
| accounts | 1 | jemalloc | 177.07 | 8.59 |
| accounts | 1 | quarter64 | 164.03 | 5.52 |
| accounts | 1 | powcap | 165.50 | 7.03 |
| accounts | 2 | shipped | 393.79 | 5.53 |
| accounts | 2 | system | 372.26 | 5.05 |
| accounts | 2 | mimalloc | 435.39 | 8.25 |
| accounts | 2 | jemalloc | 384.73 | 9.09 |
| accounts | 2 | quarter64 | 386.89 | 6.01 |
| accounts | 2 | powcap | 369.55 | 7.04 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| accounts | 1 | quarter64 | shipped | -3.5 [-11.0, +0.7] | 5/6 | +9.7 |
| accounts | 1 | quarter64 | system | -3.6 [-8.0, +0.4] | 5/6 | -0.1 |
| accounts | 1 | quarter64 | mimalloc | -14.8 [-51.6, -7.9] | 6/6 | -29.3 |
| accounts | 1 | quarter64 | jemalloc | -6.7 [-12.7, -2.5] | 6/6 | -33.9 |
| accounts | 2 | quarter64 | shipped | -3.2 [-8.6, +12.5] | 4/6 | +0.6 |
| accounts | 2 | quarter64 | system | +3.3 [-0.7, +8.6] | 1/6 | +0.2 |
| accounts | 2 | quarter64 | mimalloc | -11.1 [-50.3, -7.0] | 6/6 | -32.4 |
| accounts | 2 | quarter64 | jemalloc | +0.9 [-4.6, +14.5] | 2/6 | -34.1 |
| accounts | 1 | powcap | shipped | -3.8 [-11.0, +6.4] | 4/6 | +39.5 |
| accounts | 1 | powcap | system | -0.7 [-9.2, +2.3] | 3/6 | +29.4 |
| accounts | 1 | powcap | mimalloc | -14.6 [-48.2, -6.9] | 6/6 | -7.4 |
| accounts | 1 | powcap | jemalloc | -6.3 [-13.1, +0.5] | 5/6 | -22.4 |
| accounts | 2 | powcap | shipped | -5.5 [-14.7, +2.4] | 4/6 | +18.6 |
| accounts | 2 | powcap | system | -1.0 [-9.6, +6.0] | 3/6 | +29.1 |
| accounts | 2 | powcap | mimalloc | -18.1 [-51.1, -9.2] | 6/6 | -14.6 |
| accounts | 2 | powcap | jemalloc | -1.7 [-13.6, +11.3] | 5/6 | -22.9 |

No candidate met the CPU criterion.
