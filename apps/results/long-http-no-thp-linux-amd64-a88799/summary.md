# Static Web Server with 80,000 requests per process

Only the mimalloc control runs with `MIMALLOC_ALLOW_THP=0`.

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| http | 1 | shipped | 1862.64 | 3.07 |
| http | 1 | system | 1995.24 | 3.04 |
| http | 1 | mimalloc-no-thp | 1967.49 | 4.05 |
| http | 1 | jemalloc | 1979.28 | 5.10 |
| http | 1 | quarter64 | 1992.13 | 3.05 |
| http | 1 | powcap | 1798.63 | 3.07 |
| http | 2 | shipped | 2800.00 | 3.06 |
| http | 2 | system | 2770.55 | 3.05 |
| http | 2 | mimalloc-no-thp | 2606.88 | 4.05 |
| http | 2 | jemalloc | 2649.23 | 5.09 |
| http | 2 | quarter64 | 2546.77 | 3.04 |
| http | 2 | powcap | 2761.91 | 3.06 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| http | 1 | quarter64 | shipped | +3.7 [-0.6, +29.5] | 2/6 | -0.6 |
| http | 1 | quarter64 | system | -0.1 [-17.8, +20.9] | 3/6 | +0.2 |
| http | 1 | quarter64 | mimalloc-no-thp | +2.5 [-8.7, +20.7] | 2/6 | -24.7 |
| http | 1 | quarter64 | jemalloc | +1.1 [-3.9, +15.5] | 2/6 | -40.4 |
| http | 2 | quarter64 | shipped | -6.0 [-19.2, -0.3] | 6/6 | -0.6 |
| http | 2 | quarter64 | system | -2.6 [-25.9, +2.6] | 4/6 | +0.0 |
| http | 2 | quarter64 | mimalloc-no-thp | -1.2 [-14.8, +10.2] | 3/6 | -24.8 |
| http | 2 | quarter64 | jemalloc | -4.7 [-15.2, +16.3] | 3/6 | -40.2 |
| http | 1 | powcap | shipped | -4.3 [-19.4, +14.1] | 4/6 | +0.3 |
| http | 1 | powcap | system | -8.0 [-29.8, +9.0] | 4/6 | +0.3 |
| http | 1 | powcap | mimalloc-no-thp | -8.1 [-19.9, +19.4] | 5/6 | -24.4 |
| http | 1 | powcap | jemalloc | -10.5 [-17.9, +14.2] | 5/6 | -39.6 |
| http | 2 | powcap | shipped | -0.5 [-18.4, +10.3] | 3/6 | +1.0 |
| http | 2 | powcap | system | -1.6 [-25.2, +25.0] | 3/6 | +0.5 |
| http | 2 | powcap | mimalloc-no-thp | +2.3 [-13.9, +25.7] | 2/6 | -24.0 |
| http | 2 | powcap | jemalloc | -1.3 [-14.3, +24.0] | 3/6 | -39.8 |

No candidate met the CPU criterion.
