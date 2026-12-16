# Native qualification runs

`./test` builds every test executable through Nix and runs the unit,
lifetime and shared contract suites. Runs below used the repository at the
named commit on each native host.

| Commit | Host | Result |
|---|---|---|
| 8f1b329 | x86-64 Linux | all suites passed |
| 8f1b329 | ARM64 macOS (M4 Max) | Rust residency test failed: the system allocator kept a freed 4 MiB block resident after the cache released it |
| 35b3499 | x86-64 Linux | all suites passed |
| 35b3499 | ARM64 macOS (M4 Max) | all suites passed |
| 9f428e6 | x86-64 Linux | all suites passed, including ThreadCached |
| 9f428e6 | ARM64 macOS (M4 Max) | all suites passed, including ThreadCached |

The 8f1b329 failure measured the backing allocator rather than the cache.
The test now uses a backing that unmaps each block on release; the contract
records that page release after teardown is the backing allocator's policy.
