# [BENCHMARK_GATE]

Package `@rasm/benchmark` (`libs/typescript/developer/benchmark/`) compares every `bench` target with a stored baseline or a second build. Use `code:benchmark` for designing, judging, and comparing benchmarks.

## [01]-[CONFIGURATIONS]

Nx plugins infer `bench` without caching or parallelism and tag its project `bench:host` or `bench:headless`, and CI runs none of them:

| [INDEX] | [CONFIGURATION] | [RUNS]                                          | [WRITES]    |
| :-----: | :-------------- | :---------------------------------------------- | :---------- |
|  [01]   | Default         | Counts against the stored baseline              | Ledger rows |
|  [02]   | `update`        | Counts, refused where looser than `HEAD`        | Baseline    |
|  [03]   | `update-force`  | Counts, with `--forceBaselineReset`             | Baseline    |
|  [04]   | `paired`        | Time against the merge base, builds alternating | Ledger rows |
|  [05]   | `smoke`         | Each case once with its checks                  | Nothing     |

- `nx bench <project> -c smoke -- <flags>` passes runner flags, which runs compared with a baseline refuse as partial
- `paired` checks out the merge base of `HEAD` and `baseRef` (`origin/main` by default) into a temporary directory shared by every round. The run removes the checkout when its scope closes.
- Executor schemas state thresholds (`alpha`, `minDeltaRatio`, `allocTolerance`) as options with defaults per language
- Gate computes rounds and pairs from `alpha` and the number of series in the first round
- Runs fail on errored, skipped, or empty cases, and on a digest, case list, unit, or sampling differing from the baseline

## [02]-[BASELINES]

Gate keeps baselines and ledger in the last folder named `benchmarks` on a project's path, `tests/benchmarks/` here, and measures projects outside one ungated:
- `baselines/<ecosystem>/<platform>-<arch>-<cores>[-<gpu>]/[<toolchain>/]<suite>.json` holds count samples of one suite
- Folder `baselines/` appears with the first `-c update`, and its files are committed
- Counts without a baseline fail the run, naming the command that records one, except in C++
- Updates keep earlier samples within tolerance
- Time, `cycles`, and `energy_nj` stay out of baselines and compare under `paired` alone

## [03]-[LEDGER]

Each comparison appends one row per test to `ledger/decision.tsv` beside `baselines/`, creating the file on its first row:
- `decision` holds `revert`, `keep`, `unchanged`, or `insufficient`
- `reason` holds `zero-tolerance`, `median-regression`, `tail-regression`, `invalid-observations`, or `insufficient-resolution`
- Exact counts leave `p_value` and `q_value` empty

## [04]-[METRICS]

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
|  [10]   | `gpu_bytes`, `gpu_passes`             | Bytes processed and passes of one GPU submission   |
|  [11]   | `gpu_allocated_bytes`                 | Growth of device allocations across measured calls |

Rates (`*_per_second`, `throughput`, ratios) are context rows no comparison reads.
