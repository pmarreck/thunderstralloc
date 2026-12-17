# In-memory redb with 16- and 64-row scans

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| scans | 1 | shipped | 359.08 | 8.83 |
| scans | 1 | system | 355.48 | 8.92 |
| scans | 1 | mimalloc | 371.11 | 8.52 |
| scans | 1 | jemalloc | 346.20 | 10.92 |
| scans | 1 | quarter64 | 339.15 | 8.16 |
| scans | 1 | powcap | 340.63 | 9.27 |
| scans | 2 | shipped | 373.89 | 8.78 |
| scans | 2 | system | 378.39 | 8.92 |
| scans | 2 | mimalloc | 363.55 | 8.52 |
| scans | 2 | jemalloc | 351.29 | 10.92 |
| scans | 2 | quarter64 | 349.61 | 8.17 |
| scans | 2 | powcap | 347.13 | 9.26 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| scans | 1 | quarter64 | shipped | -5.6 [-10.0, -1.4] | 6/6 | -7.4 |
| scans | 1 | quarter64 | system | -5.1 [-12.5, -2.0] | 6/6 | -8.5 |
| scans | 1 | quarter64 | mimalloc | -8.6 [-14.7, -3.5] | 6/6 | -4.0 |
| scans | 1 | quarter64 | jemalloc | -2.7 [-11.4, +3.5] | 4/6 | -25.3 |
| scans | 2 | quarter64 | shipped | -6.3 [-10.2, -0.2] | 6/6 | -7.0 |
| scans | 2 | quarter64 | system | -5.2 [-8.6, -4.2] | 6/6 | -8.4 |
| scans | 2 | quarter64 | mimalloc | -3.4 [-10.8, +4.5] | 5/6 | -4.0 |
| scans | 2 | quarter64 | jemalloc | +0.3 [-3.2, +8.8] | 2/6 | -25.3 |
| scans | 1 | powcap | shipped | -6.0 [-9.5, +2.9] | 5/6 | +4.9 |
| scans | 1 | powcap | system | -5.9 [-10.1, -1.4] | 6/6 | +3.9 |
| scans | 1 | powcap | mimalloc | -7.0 [-16.6, -2.3] | 6/6 | +8.8 |
| scans | 1 | powcap | jemalloc | -2.0 [-10.2, +8.0] | 3/6 | -15.2 |
| scans | 2 | powcap | shipped | -7.6 [-11.4, +1.0] | 5/6 | +5.2 |
| scans | 2 | powcap | system | -6.0 [-9.8, -4.8] | 6/6 | +3.9 |
| scans | 2 | powcap | mimalloc | -5.3 [-12.4, +3.3] | 4/6 | +8.8 |
| scans | 2 | powcap | jemalloc | -1.2 [-4.5, +7.6] | 4/6 | -15.2 |

No candidate met the CPU criterion.
