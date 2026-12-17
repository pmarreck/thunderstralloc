# In-memory redb with 16- and 64-row scans

Only the mimalloc control runs with `MIMALLOC_ALLOW_THP=0`.

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| scans | 1 | shipped | 351.33 | 5.02 |
| scans | 1 | system | 342.00 | 5.04 |
| scans | 1 | mimalloc-no-thp | 346.17 | 7.03 |
| scans | 1 | jemalloc | 337.10 | 9.09 |
| scans | 1 | quarter64 | 345.37 | 6.02 |
| scans | 1 | powcap | 331.50 | 7.04 |
| scans | 2 | shipped | 515.25 | 5.04 |
| scans | 2 | system | 518.41 | 5.03 |
| scans | 2 | mimalloc-no-thp | 569.60 | 6.54 |
| scans | 2 | jemalloc | 524.07 | 8.57 |
| scans | 2 | quarter64 | 525.31 | 6.02 |
| scans | 2 | powcap | 537.46 | 7.04 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| scans | 1 | quarter64 | shipped | -1.8 [-14.3, +8.6] | 4/6 | +19.8 |
| scans | 1 | quarter64 | system | +0.3 [-1.1, +7.1] | 3/6 | +19.5 |
| scans | 1 | quarter64 | mimalloc-no-thp | -0.1 [-5.8, +8.5] | 3/6 | -14.0 |
| scans | 1 | quarter64 | jemalloc | +1.9 [-5.4, +51.0] | 1/6 | -33.6 |
| scans | 2 | quarter64 | shipped | -0.2 [-6.4, +6.3] | 3/6 | +10.0 |
| scans | 2 | quarter64 | system | +1.3 [-1.5, +11.9] | 2/6 | +19.3 |
| scans | 2 | quarter64 | mimalloc-no-thp | -3.5 [-10.9, +1.5] | 5/6 | -7.4 |
| scans | 2 | quarter64 | jemalloc | +0.6 [-2.9, +7.3] | 2/6 | -33.6 |
| scans | 1 | powcap | shipped | -4.9 [-8.8, -1.4] | 6/6 | +40.4 |
| scans | 1 | powcap | system | -2.4 [-10.4, +15.5] | 4/6 | +39.7 |
| scans | 1 | powcap | mimalloc-no-thp | -2.7 [-10.4, +7.1] | 4/6 | +0.3 |
| scans | 1 | powcap | jemalloc | -0.1 [-3.4, +36.8] | 3/6 | -22.4 |
| scans | 2 | powcap | shipped | -0.7 [-8.6, +6.3] | 3/6 | +29.9 |
| scans | 2 | powcap | system | +5.3 [-5.3, +9.7] | 2/6 | +40.2 |
| scans | 2 | powcap | mimalloc-no-thp | -4.6 [-14.2, +6.1] | 4/6 | +8.2 |
| scans | 2 | powcap | jemalloc | +0.6 [-5.3, +7.3] | 3/6 | -18.2 |

No candidate met the CPU criterion.
