# In-memory redb with eight concurrent readers

Only the mimalloc control runs with `MIMALLOC_ALLOW_THP=0`.

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| accounts | 1 | shipped | 159.64 | 5.04 |
| accounts | 1 | system | 165.00 | 5.05 |
| accounts | 1 | mimalloc-no-thp | 174.73 | 6.06 |
| accounts | 1 | jemalloc | 171.84 | 8.61 |
| accounts | 1 | quarter64 | 169.30 | 6.03 |
| accounts | 1 | powcap | 165.50 | 7.02 |
| accounts | 2 | shipped | 387.01 | 5.06 |
| accounts | 2 | system | 371.12 | 5.53 |
| accounts | 2 | mimalloc-no-thp | 384.08 | 6.55 |
| accounts | 2 | jemalloc | 386.64 | 8.58 |
| accounts | 2 | quarter64 | 382.00 | 5.54 |
| accounts | 2 | powcap | 362.60 | 7.05 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| accounts | 1 | quarter64 | shipped | +3.5 [-5.0, +8.7] | 3/6 | +19.4 |
| accounts | 1 | quarter64 | system | +3.4 [-12.6, +6.3] | 1/6 | +19.3 |
| accounts | 1 | quarter64 | mimalloc-no-thp | -3.8 [-8.7, -1.7] | 6/6 | -0.4 |
| accounts | 1 | quarter64 | jemalloc | -5.0 [-11.7, +2.8] | 4/6 | -33.6 |
| accounts | 2 | quarter64 | shipped | -1.9 [-6.2, +22.2] | 3/6 | +0.0 |
| accounts | 2 | quarter64 | system | +2.3 [-6.6, +27.2] | 2/6 | +0.3 |
| accounts | 2 | quarter64 | mimalloc-no-thp | -1.4 [-7.7, +22.9] | 3/6 | -15.3 |
| accounts | 2 | quarter64 | jemalloc | -0.7 [-7.7, +42.0] | 4/6 | -31.1 |
| accounts | 1 | powcap | shipped | +2.4 [-4.3, +8.8] | 2/6 | +29.7 |
| accounts | 1 | powcap | system | +1.2 [-9.8, +7.8] | 3/6 | +38.8 |
| accounts | 1 | powcap | mimalloc-no-thp | -5.0 [-11.2, -0.9] | 6/6 | +8.0 |
| accounts | 1 | powcap | jemalloc | -3.7 [-12.0, +4.3] | 5/6 | -18.2 |
| accounts | 2 | powcap | shipped | -6.5 [-16.7, +2.9] | 5/6 | +39.0 |
| accounts | 2 | powcap | system | +1.5 [-8.3, +2.4] | 2/6 | +28.4 |
| accounts | 2 | powcap | mimalloc-no-thp | -5.4 [-9.9, +1.2] | 5/6 | +8.1 |
| accounts | 2 | powcap | jemalloc | -5.0 [-19.3, +13.1] | 4/6 | -17.6 |

No candidate met the CPU criterion.
