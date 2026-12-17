# In-memory redb with eight concurrent readers

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| accounts | 1 | shipped | 185.03 | 5.04 |
| accounts | 1 | system | 172.89 | 5.52 |
| accounts | 1 | mimalloc | 502.34 | 6.54 |
| accounts | 1 | jemalloc | 212.48 | 9.06 |
| accounts | 1 | quarter64 | 197.92 | 6.03 |
| accounts | 1 | powcap | 191.13 | 6.06 |
| accounts | 2 | shipped | 431.21 | 5.03 |
| accounts | 2 | system | 437.34 | 6.02 |
| accounts | 2 | mimalloc | 663.00 | 6.56 |
| accounts | 2 | jemalloc | 426.14 | 8.13 |
| accounts | 2 | quarter64 | 438.33 | 6.04 |
| accounts | 2 | powcap | 418.82 | 7.04 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| accounts | 1 | quarter64 | shipped | +0.8 [-13.0, +30.8] | 2/6 | +19.9 |
| accounts | 1 | quarter64 | system | +11.1 [-29.5, +51.7] | 2/6 | +10.0 |
| accounts | 1 | quarter64 | mimalloc | -56.0 [-85.1, -39.8] | 6/6 | -7.3 |
| accounts | 1 | quarter64 | jemalloc | -8.8 [-31.1, +4.6] | 4/6 | -33.3 |
| accounts | 2 | quarter64 | shipped | +4.2 [-18.0, +21.2] | 2/6 | +20.1 |
| accounts | 2 | quarter64 | system | +2.0 [-8.5, +21.9] | 3/6 | +0.1 |
| accounts | 2 | quarter64 | mimalloc | -35.8 [-68.5, -25.8] | 6/6 | -7.6 |
| accounts | 2 | quarter64 | jemalloc | +1.8 [-8.5, +10.8] | 2/6 | -25.8 |
| accounts | 1 | powcap | shipped | +5.9 [-26.1, +48.0] | 3/6 | +20.4 |
| accounts | 1 | powcap | system | +10.6 [-4.7, +16.2] | 2/6 | +18.7 |
| accounts | 1 | powcap | mimalloc | -63.0 [-79.9, -21.1] | 6/6 | +1.3 |
| accounts | 1 | powcap | jemalloc | -8.5 [-24.6, +1.5] | 5/6 | -25.0 |
| accounts | 2 | powcap | shipped | -5.1 [-33.1, +30.3] | 4/6 | +39.8 |
| accounts | 2 | powcap | system | -5.0 [-13.6, +38.2] | 5/6 | +17.1 |
| accounts | 2 | powcap | mimalloc | -32.2 [-74.3, -27.2] | 6/6 | +8.0 |
| accounts | 2 | powcap | jemalloc | +1.9 [-25.3, +8.9] | 3/6 | -13.5 |

No candidate met the CPU criterion.
