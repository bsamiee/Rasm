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
- `@rasm/nx/check-out-merge-base` keeps one detached Git worktree per repository under `$XDG_CACHE_HOME/merge-base/`, or the cache folder of the system where it is unset. Nx supplies the shared repository identity or selects a private cache for an isolated workspace
- Shared worktrees sit outside the checkout and `~/.nx`, as Cargo and Node read the folders above a package
- Runs move that worktree to their merge base, keep what earlier runs installed and built there, and let Git repair missing links
- Runs hold its lock to their end, so comparisons of every checkout on a host take turns
- Its locked install and the tasks its own graph names before `bench` run outside the private `HOME` of timed rounds
- Files Git ignores at the workspace root (the `assets` link) are linked into it, so both sides read the same bytes
- Paths below the workspace in inherited variables (`CACHE_DIR`, `ARTIFACTS_DIR`) and search paths point into it on the base side
- Executors launch the built output of each tree, and runners generating their own harness compile it inside each tree
- Pairs alternate which build runs first, starting with the base, and the first pair's metrics with `alpha` decide the pair count
- `--minPairs=<n>` raises the pair count of times and sampled counts to `<n>`, and a pair holding an errored case ends the run, as no later pair repairs its verdict
- Undecided rows state how many rounds would decide them, which is the number to give `--minPairs`
- `@rasm/benchmark/executor` holds these steps for each plugin, whose `prepare` readies one checkout and returns how a round is measured there
- `--suite=<name>` runs one suite of a plugin measuring several (a C++ executable, a Cargo target)
- Runs refuse to measure while a variable of `distorting` is set, by default those of Metal's validation, capture and HUD
- `Comparison.measure` of `@rasm/benchmark/comparison` compares two builds of anything outside Nx

## [02]-[REPORT]

Each run writes one `<suite>.bench.json` per suite to the folder its `bench` target declares as output, removing those of the previous run first:
- `head` holds the working tree's suite, with the rounds of each metric, times in nanoseconds, and the host it ran on
- `base` holds the merge base's suite, its `host.commit` naming the merge-base commit
- `rows` holds one row per case, metric, and statistic: both values, relative change, interval, tolerance, `p`, `q`, and status
- `Comparison.Json` of `@rasm/benchmark/comparison` reads a report
- `added` names cases and metrics the head alone measures, and `dropped` those the base alone measures
- `incompatible` names cases both builds measure under different terms
- Profile runs write `head` alone
- Round outputs stay in a temporary folder until decoded, and no run folder or history survives a run
- Logs print every comparison row, then the dropped and the added names together
- Added names are judged from the next change on. A change dropping or renaming a case on purpose fails its own run and states so, and passes once its merge base lacks that case

Runs fail with `Regressed`, `Incomplete`, or `Refused`, reporting all findings together. `Refused` means a host unfit to measure on, and `Incomplete`:
- Case errored, skipped, or measuring no metric, or a run with no case
- Case or metric the base measures and the head drops, as a renamed or filtered case otherwise passes unseen
- Workload digest, unit, polarity, budget, sampling, host, toolchain, or instruction-set features differing between builds or rounds, each named with both values
- Row with rounds of one build alone or times without a ratio (`invalid`), or with too few pairs to reach `alpha` (`insufficient`)
- No metric measured in both builds

`Regressed` means a complete run with a `regressed` row, followed by the notes a decoder gave its case. Findings of a round name its build.

Rows past those checks take one status:
- `regressed` and `improved` -> `q` under `alpha` and a change past tolerance
- `undecided` -> no significant change, and an interval reaching past tolerance on its worse side. Runs pass with such a row, as more rounds decide it
- `unchanged` -> interval inside tolerance

## [03]-[REGIMES]

Each metric is judged by its own regime, tolerance scaling the base value, and one Benjamini-Hochberg correction at `alpha` covers every `p` of a run:

| [INDEX] | [METRIC]                | [TEST]                                           | [TOLERANCE]                                      |
| :-----: | :---------------------- | :----------------------------------------------- | :----------------------------------------------- |
|  [01]   | Time                    | Signed rank over per-pair log ratio of medians   | `minDeltaRatio`, `noiseFloorNs` floor            |
|  [02]   | Time P90                | Same pairs at P90, rounds of `tailSamples`       | `tailRatio`                                      |
|  [03]   | Sampled count           | Rank sum over per-round medians                  | `allocTolerance`, `allocToleranceBytes` on bytes |
|  [04]   | Exact count             | One value per build                              | Any rise                                         |
|  [05]   | `instructions` budget   | Test of its sampling                             | `instructionMinDeltaRatio`, else `minDeltaRatio` |
|  [06]   | `zero-tolerance` budget | Worst observation per build                      | Any rise                                         |
|  [07]   | `residency` budget      | Every value, as its round ends                   | `minResidency` to 1                              |
|  [08]   | Context, rate           | None                                             | Reported alone                                   |

- Time metrics carry a time unit or a name ending `_ns`, `cycles`, or `energy_nj`, and need `minPairs` pairs, 6 by default, the fewest a signed rank test takes to reach 0.05
- Rates carry a unit per second or a name ending `second`, `per_sec`, `ratio`, or `throughput`, and `context` sampling marks other context rows
- Counts a toolchain or machine decides (retired instructions, cycles, runtime-sampled bytes, binary sizes) compare here on one toolchain and host
- Polarity a decoder leaves out follows the metric's name (`fps` is better higher), budget is `latency`, and sampling is `sampled`
- Sampled counts report the interval of the ratio between both builds, where every value is above zero
- Rank tests count every arrangement while that takes under 4 million additions, tens of milliseconds, and use the normal approximation past it
- Executor schemas state each threshold as an option with its language's default
- P90 needs `tailSamples` samples a round, 100 by default, as ten hold one call above it and the quantile then reads the slowest
- Plugins with `tailRatio: 0` offer no tail option. A Google Benchmark process reports one mean a round, and a BenchmarkDotNet iteration holds the mean of a 250 ms batch, at most 20 to a round
- Slow calls inside such a batch raise its mean, so the median test finds them

## [04]-[COUNTS]

Exact counts a code path promises are assertions in the cached `test` suite of their subject, at its `tests/libs` or `tests/products` path:
- Allocations on a path, calls, passes, growth bounds, and zero leaks state their number from the algorithm, in place of a number one run printed
- Benchmarks keep a count only where a toolchain, runtime, or machine decides it

## [05]-[BREAKS]

Each language records the production change that would slow each benchmark. Rust keeps its [case catalog](../../tests/benchmarks/rust/README.md) beside the workloads.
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
|  [12]   | `gpu_created_bytes`                   | Bytes a frame uses that no recent frame did        |
|  [13]   | `pipeline_archive_bytes`              | Compiled pipelines of a case                       |
|  [13]   | `library_bytes`                       | Shader library a case loads from                   |
