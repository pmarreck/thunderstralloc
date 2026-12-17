# In-memory redb with 16- and 64-row scans

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| scans | 1 | shipped | 357.96 | 5.52 |
| scans | 1 | system | 352.05 | 5.03 |
| scans | 1 | mimalloc | 807.69 | 6.53 |
| scans | 1 | jemalloc | 379.40 | 8.59 |
| scans | 1 | quarter64 | 365.48 | 6.03 |
| scans | 1 | powcap | 319.66 | 7.01 |
| scans | 2 | shipped | 566.39 | 5.03 |
| scans | 2 | system | 589.94 | 5.04 |
| scans | 2 | mimalloc | 1091.23 | 6.04 |
| scans | 2 | jemalloc | 596.19 | 8.12 |
| scans | 2 | quarter64 | 597.99 | 6.05 |
| scans | 2 | powcap | 561.93 | 7.05 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| scans | 1 | quarter64 | shipped | -0.6 [-15.4, +15.1] | 4/6 | +10.0 |
| scans | 1 | quarter64 | system | +4.5 [-15.2, +15.0] | 2/6 | +20.2 |
| scans | 1 | quarter64 | mimalloc | -51.4 [-77.0, -41.6] | 6/6 | -6.9 |
| scans | 1 | quarter64 | jemalloc | -1.8 [-19.6, +2.8] | 4/6 | -33.2 |
| scans | 2 | quarter64 | shipped | +3.8 [-6.7, +26.1] | 1/6 | +20.5 |
| scans | 2 | quarter64 | system | +1.0 [-4.7, +15.6] | 2/6 | +19.6 |
| scans | 2 | quarter64 | mimalloc | -44.8 [-75.8, -11.8] | 6/6 | +0.0 |
| scans | 2 | quarter64 | jemalloc | +1.4 [-6.4, +7.7] | 2/6 | -25.7 |
| scans | 1 | powcap | shipped | -6.2 [-19.2, +5.2] | 4/6 | +18.1 |
| scans | 1 | powcap | system | -7.1 [-14.3, +17.7] | 4/6 | +39.4 |
| scans | 1 | powcap | mimalloc | -59.7 [-72.2, -49.3] | 6/6 | +0.1 |
| scans | 1 | powcap | jemalloc | -13.9 [-25.3, +5.5] | 5/6 | -22.9 |
| scans | 2 | powcap | shipped | +2.4 [-8.4, +4.7] | 2/6 | +40.0 |
| scans | 2 | powcap | system | -2.1 [-5.5, +5.2] | 5/6 | +39.8 |
| scans | 2 | powcap | mimalloc | -44.1 [-76.3, -21.6] | 6/6 | +16.6 |
| scans | 2 | powcap | jemalloc | -6.9 [-16.5, +12.4] | 5/6 | -13.3 |

No candidate met the CPU criterion.
