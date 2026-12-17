# Whole-program allocator comparison

Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|
| jql | 1 | shipped | 114.96 | 240.71 |
| jql | 1 | system | 139.50 | 222.95 |
| jql | 1 | mimalloc | 117.87 | 229.65 |
| jql | 1 | jemalloc | 133.13 | 197.84 |
| jql | 1 | quarter64 | 205.36 | 220.16 |
| jql | 1 | powcap | 216.21 | 287.27 |
| jql | 2 | shipped | 98.82 | 217.72 |
| jql | 2 | system | 124.07 | 204.79 |
| jql | 2 | mimalloc | 102.86 | 200.29 |
| jql | 2 | jemalloc | 119.63 | 183.59 |
| jql | 2 | quarter64 | 183.22 | 203.75 |
| jql | 2 | powcap | 197.62 | 268.74 |
| xan | 1 | shipped | 95.91 | 34.95 |
| xan | 1 | system | 95.02 | 34.82 |
| xan | 1 | mimalloc | 86.38 | 30.61 |
| xan | 1 | jemalloc | 90.48 | 34.18 |
| xan | 1 | quarter64 | 96.76 | 34.12 |
| xan | 1 | powcap | 102.64 | 34.80 |
| xan | 2 | shipped | 307.88 | 140.59 |
| xan | 2 | system | 297.67 | 140.45 |
| xan | 2 | mimalloc | 241.16 | 145.05 |
| xan | 2 | jemalloc | 284.54 | 116.40 |
| xan | 2 | quarter64 | 302.47 | 139.77 |
| xan | 2 | powcap | 286.67 | 144.13 |
| http | 1 | shipped | 331.66 | 9.87 |
| http | 1 | system | 333.35 | 9.88 |
| http | 1 | mimalloc | 310.35 | 12.79 |
| http | 1 | jemalloc | 317.73 | 16.59 |
| http | 1 | quarter64 | 307.02 | 10.10 |
| http | 1 | powcap | 312.14 | 10.09 |
| http | 2 | shipped | 374.75 | 9.95 |
| http | 2 | system | 377.09 | 10.04 |
| http | 2 | mimalloc | 347.22 | 12.82 |
| http | 2 | jemalloc | 357.69 | 16.70 |
| http | 2 | quarter64 | 347.74 | 10.27 |
| http | 2 | powcap | 352.45 | 10.25 |
| arena | 1 | shipped | 234.47 | 2.61 |
| arena | 1 | system | 234.74 | 2.62 |
| arena | 1 | mimalloc | 206.78 | 3.80 |
| arena | 1 | jemalloc | 212.96 | 6.33 |
| arena | 1 | quarter64 | 281.36 | 2.47 |
| arena | 1 | powcap | 291.45 | 2.55 |
| arena | 2 | shipped | 518.81 | 2.91 |
| arena | 2 | system | 518.59 | 2.93 |
| arena | 2 | mimalloc | 492.47 | 4.17 |
| arena | 2 | jemalloc | 499.49 | 6.48 |
| arena | 2 | quarter64 | 579.19 | 2.82 |
| arena | 2 | powcap | 589.92 | 2.84 |
| dust | 1 | shipped | 1319.52 | 46.48 |
| dust | 1 | system | 1311.33 | 46.10 |
| dust | 1 | mimalloc | 1274.18 | 49.14 |
| dust | 1 | jemalloc | 1280.20 | 51.40 |
| dust | 1 | quarter64 | 1297.07 | 45.61 |
| dust | 1 | powcap | 1298.49 | 55.71 |
| dust | 2 | shipped | 75.20 | 16.47 |
| dust | 2 | system | 75.22 | 16.47 |
| dust | 2 | mimalloc | 73.26 | 20.32 |
| dust | 2 | jemalloc | 74.29 | 22.58 |
| dust | 2 | quarter64 | 73.36 | 16.73 |
| dust | 2 | powcap | 71.97 | 17.88 |

## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|
| jql | 1 | quarter64 | shipped | +80.3 [+74.0, +84.9] | 0/6 | -8.5 |
| jql | 1 | quarter64 | system | +48.1 [+44.3, +56.0] | 0/6 | -1.3 |
| jql | 1 | quarter64 | mimalloc | +73.9 [+70.1, +81.0] | 0/6 | -4.4 |
| jql | 1 | quarter64 | jemalloc | +52.7 [+50.2, +61.5] | 0/6 | +11.3 |
| jql | 2 | quarter64 | shipped | +85.3 [+82.7, +87.9] | 0/6 | -6.3 |
| jql | 2 | quarter64 | system | +48.4 [+44.9, +54.3] | 0/6 | -0.3 |
| jql | 2 | quarter64 | mimalloc | +78.1 [+73.4, +81.6] | 0/6 | +1.7 |
| jql | 2 | quarter64 | jemalloc | +53.3 [+49.3, +55.0] | 0/6 | +11.0 |
| jql | 1 | powcap | shipped | +91.8 [+83.1, +95.9] | 0/6 | +19.2 |
| jql | 1 | powcap | system | +56.6 [+53.0, +63.6] | 0/6 | +29.1 |
| jql | 1 | powcap | mimalloc | +82.9 [+80.6, +89.8] | 0/6 | +24.7 |
| jql | 1 | powcap | jemalloc | +62.2 [+57.5, +71.1] | 0/6 | +44.9 |
| jql | 2 | powcap | shipped | +101.4 [+97.6, +102.5] | 0/6 | +23.5 |
| jql | 2 | powcap | system | +59.9 [+57.7, +65.9] | 0/6 | +31.4 |
| jql | 2 | powcap | mimalloc | +91.5 [+88.8, +97.9] | 0/6 | +34.0 |
| jql | 2 | powcap | jemalloc | +65.3 [+62.5, +68.1] | 0/6 | +46.4 |
| xan | 1 | quarter64 | shipped | +0.3 [-2.7, +14.9] | 3/6 | -2.4 |
| xan | 1 | quarter64 | system | +0.8 [-4.2, +11.6] | 3/6 | -2.0 |
| xan | 1 | quarter64 | mimalloc | +9.7 [+8.0, +22.5] | 0/6 | +11.5 |
| xan | 1 | quarter64 | jemalloc | +6.4 [-3.8, +12.7] | 1/6 | -0.2 |
| xan | 2 | quarter64 | shipped | -2.1 [-5.4, +5.3] | 4/6 | -0.6 |
| xan | 2 | quarter64 | system | +1.7 [-2.9, +5.1] | 1/6 | -0.5 |
| xan | 2 | quarter64 | mimalloc | +25.3 [+23.9, +26.7] | 0/6 | -3.6 |
| xan | 2 | quarter64 | jemalloc | +6.1 [+5.7, +6.9] | 0/6 | +20.1 |
| xan | 1 | powcap | shipped | +6.9 [-3.4, +11.4] | 1/6 | -0.4 |
| xan | 1 | powcap | system | +6.9 [-5.2, +13.3] | 2/6 | -0.1 |
| xan | 1 | powcap | mimalloc | +18.8 [+4.0, +25.3] | 0/6 | +13.7 |
| xan | 1 | powcap | jemalloc | +12.0 [-7.4, +19.4] | 1/6 | +1.8 |
| xan | 2 | powcap | shipped | -8.1 [-10.5, -0.1] | 6/6 | +2.5 |
| xan | 2 | powcap | system | -4.9 [-6.6, -0.6] | 6/6 | +2.6 |
| xan | 2 | powcap | mimalloc | +18.7 [+16.1, +19.8] | 0/6 | -0.6 |
| xan | 2 | powcap | jemalloc | +0.5 [-2.3, +2.1] | 3/6 | +23.8 |
| http | 1 | quarter64 | shipped | -6.8 [-8.4, -3.8] | 6/6 | +2.5 |
| http | 1 | quarter64 | system | -7.3 [-10.8, -6.5] | 6/6 | +2.1 |
| http | 1 | quarter64 | mimalloc | -1.3 [-1.8, -0.2] | 6/6 | -20.9 |
| http | 1 | quarter64 | jemalloc | -3.2 [-3.8, -1.9] | 6/6 | -39.2 |
| http | 2 | quarter64 | shipped | -6.9 [-8.7, -6.6] | 6/6 | +3.3 |
| http | 2 | quarter64 | system | -7.5 [-8.1, -7.1] | 6/6 | +2.3 |
| http | 2 | quarter64 | mimalloc | -0.1 [-1.3, +1.9] | 3/6 | -19.9 |
| http | 2 | quarter64 | jemalloc | -2.7 [-3.9, -1.3] | 6/6 | -38.4 |
| http | 1 | powcap | shipped | -5.3 [-7.0, -1.5] | 6/6 | +2.3 |
| http | 1 | powcap | system | -5.9 [-8.7, -4.4] | 6/6 | +2.0 |
| http | 1 | powcap | mimalloc | +0.7 [-0.6, +2.0] | 2/6 | -21.0 |
| http | 1 | powcap | jemalloc | -1.6 [-2.3, -0.0] | 6/6 | -39.2 |
| http | 2 | powcap | shipped | -6.1 [-6.9, -4.8] | 6/6 | +2.9 |
| http | 2 | powcap | system | -6.6 [-6.9, -4.9] | 6/6 | +2.2 |
| http | 2 | powcap | mimalloc | +1.7 [-0.9, +2.4] | 1/6 | -20.0 |
| http | 2 | powcap | jemalloc | -1.5 [-2.0, -1.0] | 6/6 | -38.6 |
| arena | 1 | quarter64 | shipped | +20.3 [+17.8, +26.5] | 0/6 | -5.7 |
| arena | 1 | quarter64 | system | +20.3 [+18.4, +25.4] | 0/6 | -6.0 |
| arena | 1 | quarter64 | mimalloc | +35.9 [+34.6, +41.7] | 0/6 | -35.0 |
| arena | 1 | quarter64 | jemalloc | +32.1 [+30.6, +37.4] | 0/6 | -61.0 |
| arena | 2 | quarter64 | shipped | +11.6 [+10.4, +15.4] | 0/6 | -3.2 |
| arena | 2 | quarter64 | system | +11.8 [+10.1, +15.2] | 0/6 | -4.2 |
| arena | 2 | quarter64 | mimalloc | +17.6 [+16.3, +21.6] | 0/6 | -32.6 |
| arena | 2 | quarter64 | jemalloc | +15.7 [+14.3, +20.1] | 0/6 | -56.6 |
| arena | 1 | powcap | shipped | +24.1 [+18.2, +28.4] | 0/6 | -1.8 |
| arena | 1 | powcap | system | +23.9 [+17.2, +29.1] | 0/6 | -2.4 |
| arena | 1 | powcap | mimalloc | +40.7 [+32.4, +46.7] | 0/6 | -32.8 |
| arena | 1 | powcap | jemalloc | +36.9 [+28.5, +42.4] | 0/6 | -59.8 |
| arena | 2 | powcap | shipped | +13.7 [+12.7, +14.8] | 0/6 | -2.2 |
| arena | 2 | powcap | system | +13.9 [+12.0, +14.6] | 0/6 | -2.9 |
| arena | 2 | powcap | mimalloc | +19.8 [+18.5, +21.0] | 0/6 | -31.8 |
| arena | 2 | powcap | jemalloc | +17.8 [+16.9, +19.4] | 0/6 | -56.1 |
| dust | 1 | quarter64 | shipped | -1.4 [-6.4, -0.3] | 6/6 | -1.8 |
| dust | 1 | quarter64 | system | -1.1 [-1.4, +0.4] | 5/6 | -1.0 |
| dust | 1 | quarter64 | mimalloc | +2.0 [-1.9, +3.2] | 1/6 | -6.5 |
| dust | 1 | quarter64 | jemalloc | +1.4 [+0.8, +2.3] | 0/6 | -11.0 |
| dust | 2 | quarter64 | shipped | -3.5 [-7.2, +46.6] | 5/6 | +1.0 |
| dust | 2 | quarter64 | system | -1.8 [-8.2, +1.9] | 5/6 | +1.6 |
| dust | 2 | quarter64 | mimalloc | +1.0 [-4.9, +7.0] | 2/6 | -17.7 |
| dust | 2 | quarter64 | jemalloc | +0.1 [-7.2, +2.3] | 3/6 | -25.9 |
| dust | 1 | powcap | shipped | -1.6 [-6.4, -0.8] | 6/6 | +19.1 |
| dust | 1 | powcap | system | -1.0 [-2.0, -0.6] | 6/6 | +20.3 |
| dust | 1 | powcap | mimalloc | +1.7 [-1.5, +2.3] | 1/6 | +13.6 |
| dust | 1 | powcap | jemalloc | +1.2 [+0.3, +2.7] | 0/6 | +8.6 |
| dust | 2 | powcap | shipped | -3.5 [-11.6, +41.2] | 5/6 | +8.2 |
| dust | 2 | powcap | system | -3.1 [-9.1, -0.1] | 6/6 | +8.2 |
| dust | 2 | powcap | mimalloc | -1.2 [-5.8, +3.7] | 4/6 | -11.9 |
| dust | 2 | powcap | jemalloc | -2.9 [-5.5, +2.1] | 5/6 | -21.1 |

No candidate met the CPU criterion.
