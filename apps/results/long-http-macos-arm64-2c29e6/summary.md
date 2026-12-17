# Static Web Server with 80,000 requests per process

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| http | 1 | shipped | 3163.87 | 11.44 |
| http | 1 | system | 3189.16 | 11.20 |
| http | 1 | mimalloc | 2967.73 | 12.88 |
| http | 1 | jemalloc | 3022.98 | 16.83 |
| http | 1 | quarter64 | 2965.15 | 10.11 |
| http | 1 | powcap | 3012.00 | 10.09 |
| http | 2 | shipped | 3594.17 | 11.25 |
| http | 2 | system | 3628.63 | 11.03 |
| http | 2 | mimalloc | 3378.64 | 12.84 |
| http | 2 | jemalloc | 3428.30 | 16.80 |
| http | 2 | quarter64 | 3369.68 | 10.26 |
| http | 2 | powcap | 3428.39 | 10.23 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| http | 1 | quarter64 | shipped | -6.5 [-6.7, -5.2] | 6/6 | -11.7 |
| http | 1 | quarter64 | system | -7.0 [-7.6, -6.3] | 6/6 | -9.7 |
| http | 1 | quarter64 | mimalloc | -0.3 [-1.3, +0.2] | 4/6 | -21.4 |
| http | 1 | quarter64 | jemalloc | -1.9 [-2.6, -1.3] | 6/6 | -39.9 |
| http | 2 | quarter64 | shipped | -6.3 [-7.3, -6.0] | 6/6 | -8.8 |
| http | 2 | quarter64 | system | -6.9 [-7.9, -6.1] | 6/6 | -6.9 |
| http | 2 | quarter64 | mimalloc | -0.4 [-1.4, +0.2] | 4/6 | -20.2 |
| http | 2 | quarter64 | jemalloc | -1.7 [-2.4, -1.2] | 6/6 | -38.9 |
| http | 1 | powcap | shipped | -5.0 [-5.7, -3.3] | 6/6 | -11.7 |
| http | 1 | powcap | system | -5.5 [-6.2, -4.9] | 6/6 | -9.8 |
| http | 1 | powcap | mimalloc | +1.1 [+0.3, +1.9] | 0/6 | -21.6 |
| http | 1 | powcap | jemalloc | -0.6 [-0.8, +0.4] | 5/6 | -40.1 |
| http | 2 | powcap | shipped | -4.9 [-5.5, -3.5] | 6/6 | -9.0 |
| http | 2 | powcap | system | -5.6 [-6.5, -3.4] | 6/6 | -7.3 |
| http | 2 | powcap | mimalloc | +0.9 [+0.8, +3.1] | 0/6 | -20.4 |
| http | 2 | powcap | jemalloc | -0.2 [-0.5, +1.2] | 4/6 | -39.0 |

No candidate met the CPU criterion.
