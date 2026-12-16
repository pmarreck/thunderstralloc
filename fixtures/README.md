# Workload fixtures

`traces/*.bin` are the validation traces from the feasibility study that
preceded this project, kept unchanged so results remain comparable.
`trace.sha256` verifies them; `bench/measure` checks it before measuring.

Each trace holds 16,384 events of 4 bytes: a little-endian `u16` slot in
0..2047 and a little-endian `u16` size in 16-byte units, 1..1024. An event
releases the slot's previous block, if any, and allocates its replacement.

| Trace | Requests and turnover |
|---|---|
| fixed, near, alt | One slot. Constant 64 bytes, 192–256 bytes, or alternating 64 bytes and 4 KiB |
| log1, log64, log2048 | Log-normal sizes (log mean 5.3, log SD 1.5), rounded up to 16 bytes and clipped to 16 KiB; cyclic reuse after 1, 64 or 2,048 events |
| skew | Same sizes; exponential slot popularity (rate 0.032), every tenth event uniform over 2,048 slots |
| uniform | Uniform multiples of 16 bytes up to 4 KiB; random replacement among 512 slots |
| phase | Alternating 1,024-event runs of 16–256 bytes and about 4–16 KiB; random replacement among 256 slots |
| pins | Log-normal sizes; 1,536 objects held for the whole pass, churn in 512 more slots |

The suffix is the base seed (211, 307 or 619). `traces.lua` generated them
with the `random` command-line tool, version 0.4.0, and `generator.jsonl`
records each draw's seed and arguments. Regenerating requires that tool;
measuring does not.

These are synthetic workloads. They establish how policies behave on known
patterns. They are not evidence about any particular application.
