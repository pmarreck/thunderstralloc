# Static Web Server with 80,000 requests per process

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| http | 1 | shipped | 2167.78 | 3.06 |
| http | 1 | system | 2310.56 | 3.05 |
| http | 1 | mimalloc | 2556.01 | 4.04 |
| http | 1 | jemalloc | 2204.10 | 6.57 |
| http | 1 | quarter64 | 2179.38 | 3.04 |
| http | 1 | powcap | 2198.19 | 3.07 |
| http | 2 | shipped | 2697.61 | 3.05 |
| http | 2 | system | 2632.91 | 3.06 |
| http | 2 | mimalloc | 3071.18 | 4.92 |
| http | 2 | jemalloc | 2826.26 | 5.10 |
| http | 2 | quarter64 | 2766.80 | 3.09 |
| http | 2 | powcap | 2918.20 | 3.06 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| http | 1 | quarter64 | shipped | +0.9 [-17.7, +7.1] | 3/6 | -0.6 |
| http | 1 | quarter64 | system | -8.2 [-15.8, +11.3] | 5/6 | -0.1 |
| http | 1 | quarter64 | mimalloc | -23.0 [-83.2, +8.3] | 5/6 | -24.5 |
| http | 1 | quarter64 | jemalloc | -4.6 [-10.6, +10.2] | 5/6 | -53.8 |
| http | 2 | quarter64 | shipped | +4.5 [-4.5, +8.9] | 2/6 | +1.4 |
| http | 2 | quarter64 | system | +0.3 [-2.9, +19.0] | 3/6 | +0.3 |
| http | 2 | quarter64 | mimalloc | -3.6 [-70.1, -0.2] | 6/6 | -37.5 |
| http | 2 | quarter64 | jemalloc | -0.8 [-12.4, +11.5] | 3/6 | -39.7 |
| http | 1 | powcap | shipped | +0.8 [-7.7, +9.9] | 3/6 | +1.3 |
| http | 1 | powcap | system | -4.2 [-9.1, +0.5] | 5/6 | +0.8 |
| http | 1 | powcap | mimalloc | -16.2 [-82.5, +3.1] | 5/6 | -24.7 |
| http | 1 | powcap | jemalloc | -1.2 [-4.6, +2.9] | 3/6 | -49.6 |
| http | 2 | powcap | shipped | +9.1 [+0.5, +17.2] | 0/6 | +0.3 |
| http | 2 | powcap | system | +9.3 [+2.4, +13.7] | 0/6 | +0.5 |
| http | 2 | powcap | mimalloc | -2.0 [-66.1, +12.9] | 3/6 | -37.1 |
| http | 2 | powcap | jemalloc | +0.7 [-2.9, +16.4] | 2/6 | -39.9 |

No candidate met the CPU criterion.
