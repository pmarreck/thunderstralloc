# Whole-program allocator comparison

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| jql | 1 | shipped | 483.71 | 280.04 |
| jql | 1 | system | 543.26 | 234.00 |
| jql | 1 | mimalloc | 541.62 | 263.35 |
| jql | 1 | jemalloc | 475.81 | 220.31 |
| jql | 1 | quarter64 | 619.09 | 248.76 |
| jql | 1 | powcap | 720.45 | 318.70 |
| jql | 2 | shipped | 291.57 | 266.94 |
| jql | 2 | system | 453.64 | 218.90 |
| jql | 2 | mimalloc | 264.73 | 226.81 |
| jql | 2 | jemalloc | 412.00 | 210.09 |
| jql | 2 | quarter64 | 527.01 | 233.78 |
| jql | 2 | powcap | 623.86 | 307.14 |
| xan | 1 | shipped | 295.92 | 34.21 |
| xan | 1 | system | 298.04 | 34.48 |
| xan | 1 | mimalloc | 260.95 | 44.42 |
| xan | 1 | jemalloc | 341.06 | 40.14 |
| xan | 1 | quarter64 | 315.74 | 34.58 |
| xan | 1 | powcap | 315.40 | 35.90 |
| xan | 2 | shipped | 606.18 | 126.69 |
| xan | 2 | system | 612.35 | 126.58 |
| xan | 2 | mimalloc | 503.07 | 160.45 |
| xan | 2 | jemalloc | 649.13 | 133.17 |
| xan | 2 | quarter64 | 637.72 | 126.51 |
| xan | 2 | powcap | 641.79 | 130.84 |
| http | 1 | shipped | 230.50 | 3.08 |
| http | 1 | system | 228.26 | 3.06 |
| http | 1 | mimalloc | 217.34 | 15.69 |
| http | 1 | jemalloc | 201.78 | 5.12 |
| http | 1 | quarter64 | 220.71 | 3.06 |
| http | 1 | powcap | 220.50 | 3.07 |
| http | 2 | shipped | 307.86 | 3.07 |
| http | 2 | system | 310.15 | 3.04 |
| http | 2 | mimalloc | 301.59 | 15.70 |
| http | 2 | jemalloc | 287.78 | 5.10 |
| http | 2 | quarter64 | 295.94 | 3.07 |
| http | 2 | powcap | 302.66 | 3.06 |
| arena | 1 | shipped | 475.32 | 1.05 |
| arena | 1 | system | 478.19 | 1.05 |
| arena | 1 | mimalloc | 467.22 | 9.73 |
| arena | 1 | jemalloc | 471.73 | 3.05 |
| arena | 1 | quarter64 | 478.34 | 1.04 |
| arena | 1 | powcap | 478.46 | 1.06 |
| arena | 2 | shipped | 1300.51 | 1.03 |
| arena | 2 | system | 1296.47 | 1.05 |
| arena | 2 | mimalloc | 1303.06 | 13.26 |
| arena | 2 | jemalloc | 1301.53 | 3.03 |
| arena | 2 | quarter64 | 1292.70 | 1.04 |
| arena | 2 | powcap | 1290.13 | 1.05 |
| dust | 1 | shipped | 1173.91 | 36.56 |
| dust | 1 | system | 1170.58 | 36.54 |
| dust | 1 | mimalloc | 1131.12 | 83.19 |
| dust | 1 | jemalloc | 1145.97 | 42.06 |
| dust | 1 | quarter64 | 1148.64 | 38.04 |
| dust | 1 | powcap | 1160.32 | 48.53 |
| dust | 2 | shipped | 60.51 | 6.56 |
| dust | 2 | system | 60.35 | 6.53 |
| dust | 2 | mimalloc | 62.62 | 50.95 |
| dust | 2 | jemalloc | 59.89 | 13.09 |
| dust | 2 | quarter64 | 61.08 | 8.53 |
| dust | 2 | powcap | 60.47 | 10.02 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| jql | 1 | quarter64 | shipped | +33.8 [-68.7, +86.0] | 1/6 | -11.1 |
| jql | 1 | quarter64 | system | +13.7 [+11.0, +17.4] | 0/6 | +6.5 |
| jql | 1 | quarter64 | mimalloc | +27.0 [-60.5, +97.5] | 3/6 | -5.4 |
| jql | 1 | quarter64 | jemalloc | +29.3 [+25.9, +38.2] | 0/6 | +12.8 |
| jql | 2 | quarter64 | shipped | +79.2 [+65.6, +107.7] | 0/6 | -12.2 |
| jql | 2 | quarter64 | system | +15.7 [+8.8, +25.5] | 0/6 | +6.5 |
| jql | 2 | quarter64 | mimalloc | +99.6 [+95.0, +108.7] | 0/6 | +2.9 |
| jql | 2 | quarter64 | jemalloc | +26.8 [+24.9, +36.8] | 0/6 | +11.3 |
| jql | 1 | powcap | shipped | +55.7 [-63.7, +127.0] | 1/6 | +13.7 |
| jql | 1 | powcap | system | +34.6 [+28.7, +40.7] | 0/6 | +36.4 |
| jql | 1 | powcap | mimalloc | +51.1 [-54.2, +128.8] | 2/6 | +21.1 |
| jql | 1 | powcap | jemalloc | +52.7 [+48.8, +60.1] | 0/6 | +44.7 |
| jql | 2 | powcap | shipped | +114.2 [+99.4, +134.2] | 0/6 | +15.5 |
| jql | 2 | powcap | system | +39.0 [+31.5, +41.6] | 0/6 | +40.2 |
| jql | 2 | powcap | mimalloc | +135.4 [+134.2, +141.2] | 0/6 | +35.3 |
| jql | 2 | powcap | jemalloc | +51.3 [+47.0, +57.4] | 0/6 | +46.1 |
| xan | 1 | quarter64 | shipped | +6.6 [-0.4, +10.2] | 1/6 | +1.0 |
| xan | 1 | quarter64 | system | +5.2 [-6.5, +10.6] | 1/6 | +0.3 |
| xan | 1 | quarter64 | mimalloc | +20.4 [+8.3, +22.7] | 0/6 | -22.2 |
| xan | 1 | quarter64 | jemalloc | -8.9 [-11.6, -5.0] | 6/6 | -13.9 |
| xan | 2 | quarter64 | shipped | +5.8 [+1.0, +7.6] | 0/6 | -0.2 |
| xan | 2 | quarter64 | system | +4.8 [-1.4, +6.4] | 1/6 | +0.1 |
| xan | 2 | quarter64 | mimalloc | +27.3 [+24.2, +29.9] | 0/6 | -21.2 |
| xan | 2 | quarter64 | jemalloc | -2.0 [-4.0, +0.8] | 5/6 | -4.8 |
| xan | 1 | powcap | shipped | +7.8 [-7.2, +10.6] | 1/6 | +5.1 |
| xan | 1 | powcap | system | +6.4 [-12.9, +10.1] | 1/6 | +4.0 |
| xan | 1 | powcap | mimalloc | +19.6 [+0.9, +26.7] | 0/6 | -19.1 |
| xan | 1 | powcap | jemalloc | -7.9 [-17.6, -1.8] | 6/6 | -11.4 |
| xan | 2 | powcap | shipped | +6.0 [+3.1, +8.8] | 0/6 | +3.2 |
| xan | 2 | powcap | system | +5.5 [-1.2, +7.6] | 1/6 | +3.4 |
| xan | 2 | powcap | mimalloc | +27.7 [+26.7, +30.2] | 0/6 | -18.5 |
| xan | 2 | powcap | jemalloc | -1.2 [-3.5, +2.0] | 4/6 | -1.7 |
| http | 1 | quarter64 | shipped | -4.2 [-7.5, +38.3] | 4/6 | -0.9 |
| http | 1 | quarter64 | system | -0.4 [-11.9, +6.5] | 3/6 | +0.3 |
| http | 1 | quarter64 | mimalloc | +1.0 [-8.4, +10.5] | 3/6 | -80.6 |
| http | 1 | quarter64 | jemalloc | +8.3 [-3.1, +27.9] | 1/6 | -40.5 |
| http | 2 | quarter64 | shipped | -5.1 [-12.5, +5.7] | 4/6 | -0.3 |
| http | 2 | quarter64 | system | -5.0 [-12.5, +9.2] | 5/6 | +1.0 |
| http | 2 | quarter64 | mimalloc | +1.4 [-12.0, +6.9] | 3/6 | -80.5 |
| http | 2 | quarter64 | jemalloc | +2.8 [-7.0, +12.4] | 3/6 | -39.8 |
| http | 1 | powcap | shipped | -5.8 [-27.9, +39.9] | 3/6 | -0.2 |
| http | 1 | powcap | system | -5.2 [-20.0, +0.2] | 4/6 | -0.1 |
| http | 1 | powcap | mimalloc | -1.9 [-24.2, +8.2] | 4/6 | -80.6 |
| http | 1 | powcap | jemalloc | +4.9 [-24.8, +28.2] | 2/6 | -40.5 |
| http | 2 | powcap | shipped | -2.0 [-6.5, +0.5] | 5/6 | -0.6 |
| http | 2 | powcap | system | -2.0 [-7.8, +0.9] | 4/6 | +0.6 |
| http | 2 | powcap | mimalloc | -0.5 [-4.7, +7.0] | 3/6 | -80.7 |
| http | 2 | powcap | jemalloc | +3.8 [+0.7, +7.2] | 0/6 | -40.0 |
| arena | 1 | quarter64 | shipped | +0.6 [-0.1, +0.8] | 1/6 | -1.9 |
| arena | 1 | quarter64 | system | +0.3 [-1.0, +0.7] | 2/6 | -1.3 |
| arena | 1 | quarter64 | mimalloc | +2.4 [+2.1, +2.8] | 0/6 | -89.4 |
| arena | 1 | quarter64 | jemalloc | +1.5 [-2.7, +1.9] | 1/6 | -66.0 |
| arena | 2 | quarter64 | shipped | -0.6 [-3.5, +2.3] | 5/6 | -0.4 |
| arena | 2 | quarter64 | system | -0.4 [-3.4, +2.5] | 5/6 | -0.6 |
| arena | 2 | quarter64 | mimalloc | -0.9 [-3.5, -0.3] | 6/6 | -92.2 |
| arena | 2 | quarter64 | jemalloc | -0.6 [-1.3, +0.7] | 5/6 | -65.8 |
| arena | 1 | powcap | shipped | +0.5 [+0.0, +0.9] | 0/6 | +2.1 |
| arena | 1 | powcap | system | +0.1 [-0.8, +0.8] | 2/6 | +0.6 |
| arena | 1 | powcap | mimalloc | +2.4 [+1.8, +2.8] | 0/6 | -88.7 |
| arena | 1 | powcap | jemalloc | +1.4 [-2.4, +1.6] | 1/6 | -65.2 |
| arena | 2 | powcap | shipped | -1.0 [-2.6, +0.3] | 5/6 | +2.3 |
| arena | 2 | powcap | system | -0.6 [-2.5, +0.4] | 5/6 | +0.6 |
| arena | 2 | powcap | mimalloc | -0.9 [-3.8, +0.3] | 5/6 | -92.1 |
| arena | 2 | powcap | jemalloc | -0.9 [-1.6, +0.4] | 5/6 | -65.3 |
| dust | 1 | quarter64 | shipped | -3.1 [-8.0, +2.1] | 5/6 | +2.7 |
| dust | 1 | quarter64 | system | -1.5 [-3.6, -0.1] | 6/6 | +4.1 |
| dust | 1 | quarter64 | mimalloc | +1.3 [-1.2, +6.6] | 2/6 | -54.3 |
| dust | 1 | quarter64 | jemalloc | +1.8 [-0.9, +3.1] | 2/6 | -10.7 |
| dust | 2 | quarter64 | shipped | -3.3 [-54.9, +10.4] | 4/6 | +21.5 |
| dust | 2 | quarter64 | system | -1.0 [-12.5, +8.6] | 3/6 | +22.3 |
| dust | 2 | quarter64 | mimalloc | -4.3 [-10.6, +2.9] | 4/6 | -83.9 |
| dust | 2 | quarter64 | jemalloc | +1.1 [-3.1, +8.7] | 3/6 | -34.7 |
| dust | 1 | powcap | shipped | -1.4 [-6.9, +2.8] | 4/6 | +31.4 |
| dust | 1 | powcap | system | -0.6 [-2.3, +1.8] | 4/6 | +32.8 |
| dust | 1 | powcap | mimalloc | +2.3 [-0.3, +7.8] | 1/6 | -41.7 |
| dust | 1 | powcap | jemalloc | +3.1 [-0.2, +4.7] | 1/6 | +15.1 |
| dust | 2 | powcap | shipped | -3.2 [-57.1, +20.9] | 4/6 | +45.5 |
| dust | 2 | powcap | system | +1.5 [-16.7, +19.0] | 3/6 | +46.4 |
| dust | 2 | powcap | mimalloc | -3.7 [-18.4, +12.7] | 5/6 | -80.3 |
| dust | 2 | powcap | jemalloc | +1.8 [-6.3, +18.0] | 2/6 | -24.1 |

No candidate met the CPU criterion.
