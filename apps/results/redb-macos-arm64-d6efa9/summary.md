# In-memory redb with eight concurrent readers

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| accounts | 1 | shipped | 124.09 | 8.47 |
| accounts | 1 | system | 123.11 | 8.48 |
| accounts | 1 | mimalloc | 122.13 | 8.36 |
| accounts | 1 | jemalloc | 123.38 | 10.68 |
| accounts | 1 | quarter64 | 123.72 | 8.14 |
| accounts | 1 | powcap | 121.40 | 9.24 |
| accounts | 2 | shipped | 358.91 | 8.88 |
| accounts | 2 | system | 364.94 | 8.88 |
| accounts | 2 | mimalloc | 366.30 | 8.50 |
| accounts | 2 | jemalloc | 348.11 | 10.93 |
| accounts | 2 | quarter64 | 337.84 | 8.14 |
| accounts | 2 | powcap | 335.87 | 9.23 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| accounts | 1 | quarter64 | shipped | -1.0 [-2.4, +3.0] | 3/6 | -3.9 |
| accounts | 1 | quarter64 | system | +0.9 [-1.6, +3.1] | 2/6 | -4.0 |
| accounts | 1 | quarter64 | mimalloc | +1.2 [-0.6, +3.8] | 1/6 | -2.6 |
| accounts | 1 | quarter64 | jemalloc | -0.1 [-2.5, +3.7] | 3/6 | -23.8 |
| accounts | 2 | quarter64 | shipped | -5.3 [-10.8, +5.7] | 5/6 | -8.3 |
| accounts | 2 | quarter64 | system | -6.0 [-12.0, +0.2] | 5/6 | -8.3 |
| accounts | 2 | quarter64 | mimalloc | -4.0 [-10.5, -0.3] | 6/6 | -4.1 |
| accounts | 2 | quarter64 | jemalloc | +0.2 [-12.4, +2.5] | 3/6 | -25.5 |
| accounts | 1 | powcap | shipped | -2.6 [-4.6, +0.9] | 5/6 | +9.0 |
| accounts | 1 | powcap | system | -1.6 [-3.1, +0.7] | 5/6 | +9.1 |
| accounts | 1 | powcap | mimalloc | -0.6 [-2.5, +0.4] | 5/6 | +10.5 |
| accounts | 1 | powcap | jemalloc | -2.1 [-4.9, -0.3] | 6/6 | -13.5 |
| accounts | 2 | powcap | shipped | -5.1 [-13.9, -2.8] | 6/6 | +4.2 |
| accounts | 2 | powcap | system | -10.1 [-14.5, -0.1] | 6/6 | +4.1 |
| accounts | 2 | powcap | mimalloc | -7.9 [-12.7, -2.3] | 6/6 | +8.8 |
| accounts | 2 | powcap | jemalloc | -5.6 [-11.0, +1.1] | 5/6 | -15.4 |

No candidate met the CPU criterion.
