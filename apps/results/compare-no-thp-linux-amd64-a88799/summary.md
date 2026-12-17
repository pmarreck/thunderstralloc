# Whole-program allocator comparison

Only the mimalloc control runs with `MIMALLOC_ALLOW_THP=0`.

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| jql | 1 | shipped | 335.61 | 278.90 |
| jql | 1 | system | 529.23 | 234.14 |
| jql | 1 | mimalloc-no-thp | 448.44 | 225.53 |
| jql | 1 | jemalloc | 466.90 | 220.12 |
| jql | 1 | quarter64 | 614.33 | 248.87 |
| jql | 1 | powcap | 704.02 | 318.37 |
| jql | 2 | shipped | 304.52 | 266.96 |
| jql | 2 | system | 448.94 | 219.67 |
| jql | 2 | mimalloc-no-thp | 382.69 | 198.54 |
| jql | 2 | jemalloc | 410.08 | 211.05 |
| jql | 2 | quarter64 | 523.79 | 232.51 |
| jql | 2 | powcap | 630.54 | 307.39 |
| xan | 1 | shipped | 276.73 | 34.61 |
| xan | 1 | system | 285.66 | 34.51 |
| xan | 1 | mimalloc-no-thp | 272.38 | 33.09 |
| xan | 1 | jemalloc | 305.72 | 40.11 |
| xan | 1 | quarter64 | 297.02 | 34.59 |
| xan | 1 | powcap | 299.98 | 35.08 |
| xan | 2 | shipped | 605.92 | 126.90 |
| xan | 2 | system | 616.35 | 127.02 |
| xan | 2 | mimalloc-no-thp | 620.20 | 147.11 |
| xan | 2 | jemalloc | 657.00 | 133.15 |
| xan | 2 | quarter64 | 647.78 | 126.44 |
| xan | 2 | powcap | 642.21 | 131.11 |
| http | 1 | shipped | 231.74 | 3.06 |
| http | 1 | system | 223.21 | 3.05 |
| http | 1 | mimalloc-no-thp | 216.01 | 4.05 |
| http | 1 | jemalloc | 234.18 | 5.11 |
| http | 1 | quarter64 | 216.39 | 3.07 |
| http | 1 | powcap | 209.16 | 3.05 |
| http | 2 | shipped | 312.39 | 3.05 |
| http | 2 | system | 302.79 | 3.06 |
| http | 2 | mimalloc-no-thp | 294.51 | 4.06 |
| http | 2 | jemalloc | 301.85 | 5.11 |
| http | 2 | quarter64 | 296.38 | 3.05 |
| http | 2 | powcap | 297.52 | 3.08 |
| arena | 1 | shipped | 482.71 | 1.05 |
| arena | 1 | system | 478.57 | 1.03 |
| arena | 1 | mimalloc-no-thp | 468.67 | 1.52 |
| arena | 1 | jemalloc | 478.24 | 3.04 |
| arena | 1 | quarter64 | 480.30 | 1.05 |
| arena | 1 | powcap | 481.04 | 1.05 |
| arena | 2 | shipped | 1297.65 | 1.05 |
| arena | 2 | system | 1300.87 | 1.05 |
| arena | 2 | mimalloc-no-thp | 1305.14 | 1.03 |
| arena | 2 | jemalloc | 1303.80 | 3.09 |
| arena | 2 | quarter64 | 1292.71 | 1.05 |
| arena | 2 | powcap | 1290.85 | 1.04 |
| dust | 1 | shipped | 1151.47 | 36.54 |
| dust | 1 | system | 1151.93 | 36.56 |
| dust | 1 | mimalloc-no-thp | 1139.79 | 38.09 |
| dust | 1 | jemalloc | 1138.39 | 41.58 |
| dust | 1 | quarter64 | 1163.34 | 38.05 |
| dust | 1 | powcap | 1181.20 | 48.53 |
| dust | 2 | shipped | 62.29 | 7.07 |
| dust | 2 | system | 61.33 | 6.52 |
| dust | 2 | mimalloc-no-thp | 57.11 | 9.57 |
| dust | 2 | jemalloc | 59.11 | 12.12 |
| dust | 2 | quarter64 | 58.12 | 8.03 |
| dust | 2 | powcap | 60.29 | 9.55 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| jql | 1 | quarter64 | shipped | +85.1 [+44.8, +96.6] | 0/6 | -10.8 |
| jql | 1 | quarter64 | system | +16.9 [+14.3, +19.9] | 0/6 | +6.3 |
| jql | 1 | quarter64 | mimalloc-no-thp | +38.4 [+31.3, +43.0] | 0/6 | +10.0 |
| jql | 1 | quarter64 | jemalloc | +32.5 [+28.3, +41.7] | 0/6 | +13.0 |
| jql | 2 | quarter64 | shipped | +70.7 [+63.6, +101.4] | 0/6 | -12.9 |
| jql | 2 | quarter64 | system | +17.2 [+15.3, +20.6] | 0/6 | +5.8 |
| jql | 2 | quarter64 | mimalloc-no-thp | +39.0 [+35.7, +43.4] | 0/6 | +17.1 |
| jql | 2 | quarter64 | jemalloc | +29.3 [+22.6, +31.3] | 0/6 | +10.6 |
| jql | 1 | powcap | shipped | +106.8 [+65.4, +121.1] | 0/6 | +14.2 |
| jql | 1 | powcap | system | +33.2 [+28.4, +38.2] | 0/6 | +35.9 |
| jql | 1 | powcap | mimalloc-no-thp | +55.9 [+54.6, +59.8] | 0/6 | +41.0 |
| jql | 1 | powcap | jemalloc | +50.7 [+47.9, +58.4] | 0/6 | +44.6 |
| jql | 2 | powcap | shipped | +105.1 [+91.5, +140.7] | 0/6 | +15.2 |
| jql | 2 | powcap | system | +40.4 [+37.1, +43.8] | 0/6 | +40.0 |
| jql | 2 | powcap | mimalloc-no-thp | +65.4 [+61.7, +70.8] | 0/6 | +54.9 |
| jql | 2 | powcap | jemalloc | +53.0 [+49.5, +58.0] | 0/6 | +45.9 |
| xan | 1 | quarter64 | shipped | +8.1 [+5.0, +9.1] | 0/6 | -0.0 |
| xan | 1 | quarter64 | system | +3.8 [+0.8, +8.0] | 0/6 | +0.2 |
| xan | 1 | quarter64 | mimalloc-no-thp | +9.2 [-7.1, +13.9] | 1/6 | +4.5 |
| xan | 1 | quarter64 | jemalloc | -2.4 [-11.3, +4.5] | 5/6 | -13.7 |
| xan | 2 | quarter64 | shipped | +6.5 [+4.1, +8.3] | 0/6 | -0.2 |
| xan | 2 | quarter64 | system | +4.5 [+3.6, +7.9] | 0/6 | -0.4 |
| xan | 2 | quarter64 | mimalloc-no-thp | +4.5 [+2.7, +7.0] | 0/6 | -14.1 |
| xan | 2 | quarter64 | jemalloc | -1.6 [-3.1, +1.0] | 4/6 | -5.0 |
| xan | 1 | powcap | shipped | +8.4 [+7.2, +9.7] | 0/6 | +1.3 |
| xan | 1 | powcap | system | +4.8 [+2.1, +8.0] | 0/6 | +1.2 |
| xan | 1 | powcap | mimalloc-no-thp | +10.1 [-6.0, +13.5] | 1/6 | +6.0 |
| xan | 1 | powcap | jemalloc | -1.7 [-8.7, +3.8] | 4/6 | -12.6 |
| xan | 2 | powcap | shipped | +5.8 [+2.6, +7.3] | 0/6 | +3.5 |
| xan | 2 | powcap | system | +4.3 [+0.1, +8.6] | 0/6 | +3.4 |
| xan | 2 | powcap | mimalloc-no-thp | +3.4 [+0.6, +7.5] | 0/6 | -11.0 |
| xan | 2 | powcap | jemalloc | -2.4 [-3.6, -0.6] | 6/6 | -1.5 |
| http | 1 | quarter64 | shipped | -7.6 [-28.3, +8.6] | 5/6 | +0.3 |
| http | 1 | quarter64 | system | -1.6 [-24.1, +7.7] | 4/6 | +0.7 |
| http | 1 | quarter64 | mimalloc-no-thp | -2.5 [-20.3, +21.0] | 5/6 | -24.3 |
| http | 1 | quarter64 | jemalloc | -8.0 [-29.4, +10.1] | 5/6 | -39.9 |
| http | 2 | quarter64 | shipped | -3.0 [-9.5, -1.6] | 6/6 | +0.8 |
| http | 2 | quarter64 | system | -3.8 [-8.8, +15.8] | 4/6 | +0.1 |
| http | 2 | quarter64 | mimalloc-no-thp | -0.2 [-7.4, +11.9] | 3/6 | -24.6 |
| http | 2 | quarter64 | jemalloc | -2.5 [-8.0, +10.0] | 5/6 | -40.1 |
| http | 1 | powcap | shipped | -9.3 [-21.2, -5.1] | 6/6 | -0.4 |
| http | 1 | powcap | system | -7.3 [-16.5, -1.3] | 6/6 | -0.1 |
| http | 1 | powcap | mimalloc-no-thp | -5.9 [-12.4, +5.7] | 5/6 | -24.8 |
| http | 1 | powcap | jemalloc | -9.6 [-22.4, -3.7] | 6/6 | -40.3 |
| http | 2 | powcap | shipped | -3.9 [-11.8, +1.2] | 5/6 | +0.8 |
| http | 2 | powcap | system | -2.5 [-10.0, +13.1] | 5/6 | -0.1 |
| http | 2 | powcap | mimalloc-no-thp | +1.0 [-9.2, +11.3] | 3/6 | -24.1 |
| http | 2 | powcap | jemalloc | -0.6 [-10.3, +7.5] | 4/6 | -39.8 |
| arena | 1 | quarter64 | shipped | -0.1 [-4.3, +1.8] | 3/6 | +0.0 |
| arena | 1 | quarter64 | system | +0.4 [-4.6, +2.9] | 1/6 | +2.5 |
| arena | 1 | quarter64 | mimalloc-no-thp | +2.9 [-2.6, +5.0] | 1/6 | -23.9 |
| arena | 1 | quarter64 | jemalloc | +0.3 [-2.3, +3.2] | 3/6 | -65.6 |
| arena | 2 | quarter64 | shipped | -0.3 [-0.6, -0.1] | 6/6 | -0.0 |
| arena | 2 | quarter64 | system | -0.3 [-1.0, -0.1] | 6/6 | -0.2 |
| arena | 2 | quarter64 | mimalloc-no-thp | -1.0 [-1.5, +0.2] | 4/6 | +0.8 |
| arena | 2 | quarter64 | jemalloc | -0.7 [-1.9, -0.4] | 6/6 | -66.1 |
| arena | 1 | powcap | shipped | -0.3 [-1.9, +0.6] | 4/6 | +1.1 |
| arena | 1 | powcap | system | +0.3 [-1.8, +1.4] | 2/6 | +2.7 |
| arena | 1 | powcap | mimalloc-no-thp | +2.6 [+0.3, +4.1] | 0/6 | +1.5 |
| arena | 1 | powcap | jemalloc | +1.0 [-3.7, +2.7] | 2/6 | -65.4 |
| arena | 2 | powcap | shipped | -0.5 [-0.8, +0.8] | 5/6 | -1.1 |
| arena | 2 | powcap | system | -0.6 [-1.1, +0.9] | 5/6 | -0.2 |
| arena | 2 | powcap | mimalloc-no-thp | -1.1 [-1.9, +1.3] | 5/6 | -0.4 |
| arena | 2 | powcap | jemalloc | -0.9 [-1.2, -0.3] | 6/6 | -66.0 |
| dust | 1 | quarter64 | shipped | -0.5 [-5.7, +5.2] | 4/6 | +5.3 |
| dust | 1 | quarter64 | system | -0.7 [-1.3, +3.5] | 4/6 | +5.4 |
| dust | 1 | quarter64 | mimalloc-no-thp | +1.9 [-1.3, +3.8] | 1/6 | -0.1 |
| dust | 1 | quarter64 | jemalloc | +1.5 [-0.8, +5.7] | 1/6 | -7.3 |
| dust | 2 | quarter64 | shipped | -7.0 [-17.7, -2.3] | 6/6 | +14.2 |
| dust | 2 | quarter64 | system | -6.4 [-9.4, -0.7] | 6/6 | +15.5 |
| dust | 2 | quarter64 | mimalloc-no-thp | +2.4 [-2.9, +4.3] | 2/6 | -21.3 |
| dust | 2 | quarter64 | jemalloc | -1.1 [-3.8, +0.5] | 4/6 | -33.5 |
| dust | 1 | powcap | shipped | +1.1 [-4.0, +4.7] | 2/6 | +32.8 |
| dust | 1 | powcap | system | +0.9 [-0.8, +3.6] | 1/6 | +32.7 |
| dust | 1 | powcap | mimalloc-no-thp | +3.2 [+0.2, +4.8] | 0/6 | +26.1 |
| dust | 1 | powcap | jemalloc | +3.2 [-0.3, +5.9] | 1/6 | +18.0 |
| dust | 2 | powcap | shipped | -6.3 [-8.4, +1.5] | 4/6 | +34.8 |
| dust | 2 | powcap | system | -0.9 [-9.5, +2.7] | 3/6 | +46.9 |
| dust | 2 | powcap | mimalloc-no-thp | +6.8 [+0.0, +10.5] | 0/6 | -4.4 |
| dust | 2 | powcap | jemalloc | +1.7 [-0.9, +11.7] | 2/6 | -21.5 |

No candidate met the CPU criterion.
