# [BENCHMARK_GATE]

Package `@rasm/benchmark` (`libs/typescript/developer/benchmark/`) compares every `bench` target's working tree with the merge base of `HEAD` over interleaved rounds on one host. Use `code:benchmark` for designing, judging, and comparing benchmarks.

## [01]-[COMMANDS]

Nx plugins infer `bench` without caching or parallelism, and CI runs none of them:

| [INDEX] | [COMMAND]                         | [RUNS]                                                                    |
| :-----: | :-------------------------------- | :------------------------------------------------------------------------ |
|  [01]   | `nx bench <project>`              | Working tree against the merge base of `HEAD` and `nx.json` `defaultBase` |
|  [02]   | `nx bench <project> --base=<ref>` | Working tree against the merge base of `HEAD` and `<ref>`                 |

- Runner arguments after `--` reach both builds alike, so a filtered run compares the cases it selects
- Options of a filtered run follow `--` as well (`nx bench <project> -- --base=<ref> <filter>`), as Nx drops those before it without a word
- Branches rebase onto `main` before a run, as the gate refuses a merge base from before a change of metrics or workloads
- Configurations hold a runner's profiles (traces, stacks, analysis), which run without a verdict
- `@rasm/nx/checkouts` keeps one detached Git worktree per repository under `$XDG_CACHE_HOME/merge-base/`, or the cache folder of the system where it is unset. Nx supplies the shared repository identity or selects a private cache for an isolated workspace
- Shared worktrees sit outside the checkout and `~/.nx`, as Cargo and Node read the folders above a package
- Runs move that worktree to their merge base, keep what earlier runs installed and built there, and let Git repair missing links
- Runs hold its lock to their end, so comparisons of every checkout on a host take turns
- Its locked install and the tasks its own graph names before `bench` run outside the private `HOME` of timed rounds
- Files Git ignores at the workspace root (the `assets` link) are linked into it, so both sides read the same bytes
- Paths below the workspace in inherited variables (`CACHE_DIR`, `ARTIFACTS_DIR`) and search paths point into it on the base side
- Executors launch the built output of each tree, and runners generating their own harness compile it inside each tree
- Pairs alternate which build runs first, starting with the base, and the first pair's metrics with `alpha` decide the pair count
- Executors with a round floor option raise the pair count to that floor, and a case erroring in the first pair ends the run there

## [02]-[REPORT]

Each run writes one current report to the path its `bench` target declares as output, replacing the previous report atomically:
- `head` holds the working tree's suite, with every round and the host it ran on
- `base` holds the merge base's suite, its `host.commit` naming the merge-base commit
- `comparisons` holds one row per case, metric, and statistic: medians, relative change, interval, `p`, `q`, status, and reason
- Profile runs write `head` alone
- Round outputs stay in scoped temporary storage until decoded, and no run folder or history survives a run
- Logs print every comparison row, and cases the head adds print as unjudged

Runs fail on any finding, all of them reported together:
- Case errored, skipped, or measuring no metric, a run with no case, or a suite other than the target's
- Case or metric the base measures and the head drops
- Workload digest, unit, polarity, budget, sampling, host, toolchain, or instruction-set features differing between builds
- Comparison with too few valid observations (`invalid-observations`) or too few pairs to reach `alpha` (`insufficient-resolution`)
- Regression (`median-regression`, `tail-regression`, `zero-tolerance`)
- No metric measured in both builds

## [03]-[REGIMES]

Each metric is judged by its own regime, tolerance scaling the base value, and one Benjamini-Hochberg correction at `alpha` covers every `p` of a run:

| [INDEX] | [METRIC]                | [TEST]                                           | [TOLERANCE]                                      |
| :-----: | :---------------------- | :----------------------------------------------- | :----------------------------------------------- |
|  [01]   | Time                    | Signed rank over per-pair log ratio of medians   | `minDeltaRatio`, `noiseFloorNs` floor            |
|  [02]   | Time P90                | Same pairs at P90, rounds of 100 samples or more | `tailRatio`                                      |
|  [03]   | Sampled count           | Rank sum over per-round medians                  | `allocTolerance`, `allocToleranceBytes` on bytes |
|  [04]   | Exact count             | One value per build                              | Any rise                                         |
|  [05]   | `instructions` budget   | Test of its sampling                             | `instructionMinDeltaRatio`, else `minDeltaRatio` |
|  [06]   | `zero-tolerance` budget | Worst observation per build                      | Any rise                                         |
|  [07]   | Context, rate           | None                                             | Reported alone                                   |

- Time metrics carry a time unit or a name ending `_ns`, `cycles`, or `energy_nj`, and need 6 pairs at least
- Rates carry a unit per second or a name ending `second`, `per_sec`, `ratio`, or `throughput`, and `context` sampling marks other context rows
- Counts a toolchain or machine decides (retired instructions, cycles, runtime-sampled bytes, binary sizes) compare here on one toolchain and host
- Executor schemas state each threshold as an option with its language's default

## [04]-[COUNTS]

Exact counts a code path promises are assertions in the cached `test` suite of their subject, at its `tests/libs` or `tests/products` path:
- Allocations on a path, calls, passes, growth bounds, and zero leaks state their number from the algorithm, in place of a number one run printed
- Benchmarks keep a count only where a toolchain, runtime, or machine decides it

## [05]-[BREAKS]

Every benchmark names the production change that turns it red, in one table of its language guide (`docs/benchmarks/<lang>.md`):
- Rows hold a suite or case group, the change turning it red, and the metric that change moves
- Benchmark with no named change is deleted with its fixtures and manifest rows

## [06]-[METRICS]

Decoders write one name per quantity in every language, `snake_case` with a unit suffix (`_ns`, `_bytes`, `_nj`), counts plural or `_count`:

| [INDEX] | [METRIC]                              | [QUANTITY]                                         |
| :-----: | :------------------------------------ | :------------------------------------------------- |
|  [01]   | `wall_ns`, `cpu_ns`, `gpu_ns`         | Wall, CPU, or GPU time                             |
|  [02]   | `encode_ns`, `cpu_wait_ns`            | Host time encoding GPU work, or waiting for it     |
|  [03]   | `pass_<label>_ns`, `stage_<label>_ns` | GPU time of one pass or stage                      |
|  [04]   | `cycles`, `energy_nj`                 | Processor cycles, energy                           |
|  [05]   | `instructions`                        | Retired instructions                               |
|  [06]   | `alloc_count`, `alloc_bytes`          | Heap allocations, bytes allocated                  |
|  [07]   | `peak_bytes`, `live_bytes`            | Heap peak above entry, bytes retained              |
|  [08]   | `footprint_bytes`                     | Physical footprint within the measured interval    |
|  [09]   | `resident_peak_bytes`                 | Resident peak of the process                       |
|  [10]   | `gpu_bytes`, `gpu_passes`             | Submission resource bytes and encoded GPU passes   |
|  [11]   | `gpu_allocated_bytes`                 | Growth of device allocations across measured calls |
|  [12]   | `gpu_argument_tables`                 | Argument tables retained for one GPU submission    |
