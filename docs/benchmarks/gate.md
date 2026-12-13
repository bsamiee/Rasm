# [BENCHMARK_GATE]

Gate model every benchmark guide follows: what each metric compares against, the statistics and thresholds deciding a verdict, the baseline key, the ledger, metric names, CI hosts, and project layout. Language guides state their tool's mapping onto this model and never restate it.

## [01]-[METRIC_CLASSES]

Each metric belongs to one class by what its value depends on:

| [INDEX] | [CLASS]       | [DEPENDS_ON]                | [COMPARED_WITH]       | [EXAMPLES]                                            |
| :-----: | :------------ | :-------------------------- | :-------------------- | :---------------------------------------------------- |
|  [01]   | Exact count   | Code, input, toolchain      | Stored baseline       | Callgrind `instructions`, `alloc_count`, `type_count` |
|  [02]   | Sampled count | Same, with kernel and JIT   | Stored baseline       | PMU `instructions`, parallel `alloc_count`            |
|  [03]   | Timing        | Clock, thermal, cache state | Paired merge-base run | `wall_ns`, `cpu_ns`, `gpu_ns`, `cycles`, `energy_nj`  |

Class rules:
- Timing never compares against a stored sample, as sessions on one machine and CPU models in a hosted pool differ by more than any regression budget
- Screening timing against a stored run and rerunning on a `revert` checks false positives alone, as a slow stored session hides a real regression
- Drift across many commits is a paired run against an older base commit, never a stored series
- Exact counts repeat to the unit across runs of one build, and the decoder declares a source exact (Callgrind, single-threaded allocation counts)
- Sampled counts vary between runs of one build (kernel entries in `rusage`, V8 tiers, work stealing), and their decoder marks them sampled
- Parallel cases mark their allocation counts sampled, as work stealing changes them per run
- Derived rates (`throughput`, `*_per_second`, `mpix_per_sec`) stay out of `Suite` metrics, as each repeats its time metric's test in the family
- Accuracy values (`denoised_mse`, error norms) are oracles or run context, never `Suite` metrics

## [02]-[PAIRED_SESSIONS]

Configuration `paired` measures the merge-base build and the head build on one machine in one session:
1. `BenchGate.base` writes `git archive <base>` into `bench/<sha>/` of the Nx workspace data folder, and the executor builds it with the head's toolchain and preset, cached per commit
2. Dependencies install offline from the base tree's lock file (`pnpm install --frozen-lockfile --offline`, `uv sync --locked --offline`)
3. Base and head run in pairs, alternating which side runs first (ABBA), each side a fresh process per round
4. Pairs compare the cases both sides hold, a case the head dropped refuses the run, and a case new in the head waits for a base holding it
5. Round values are per-operation medians, so per-process iteration calibration (Criterion, pytest-benchmark, BenchmarkDotNet) needs no pinning
6. Harnesses whose batch size changes what one sample measures (tinybench batch `k`) reuse the first head round's batch size on both sides
7. `Suite.merge` joins each side's rounds into one `Suite`, and the gate's paired comparison writes ledger rows and no baseline

Pair forms:
- Alternating rounds: one fresh process per side per pair, a unit every harness of [07]-[METRIC_NAMES] supports
- Concurrent samples: Tango runs both builds as child processes meeting at a barrier per sample, so each sample pair shares one machine state
- Concurrent pairs need a single-threaded, compute-bound case with an idle P-core per process, and parallel or memory-bound cases alternate rounds
- PR runs take the merge base of the pull request and `main`, scheduled drift runs take `main` as of 7 days before

## [03]-[STATISTICS]

One significance level, `alpha` 0.05, holds for every ecosystem, with Benjamini-Hochberg adjustment over each gate call's tested metrics at any family size:

| [INDEX] | [COMPARISON]   | [UNIT]                     | [TEST]                                   | [SMALLEST_P]      |
| :-----: | :------------- | :------------------------- | :--------------------------------------- | :---------------- |
|  [01]   | Paired timing  | `ln(head / base)` per pair | Wilcoxon signed-rank, two-sided          | `2 / 2ⁿ`, n pairs |
|  [02]   | Paired tail    | `ln(head P90 / base P90)`  | Wilcoxon signed-rank, two-sided          | `2 / 2ⁿ`, n pairs |
|  [03]   | Stored sampled | Round medians per side     | Mann-Whitney U, exact                    | `2 / C(2r, r)`    |
|  [04]   | Stored exact   | One value per side         | None, tolerance against the stored value | None              |

Verdict rules:
- Pair values are per-operation medians of each round, so sample counts of time-budgeted harnesses (package-benchmark `maxDuration`) can differ
- Concurrent Tango pairs use each sample pair, with the normal approximation past 50 pairs
- Paired shift is the Hodges-Lehmann estimate of the log ratios, and its Walsh-average interval at `1 − alpha` goes to the ledger
- Timing regresses when `q < alpha`, the shift exceeds `minDeltaRatio`, and the absolute shift exceeds the series noise floor
- Tail regresses on the same test over per-pair P90 ratios past `tailRatio`, for series holding 10 or more samples per round
- Sampled counts regress when `q < alpha` and the median rises past the series tolerance
- Exact counts regress when the value rises past the series tolerance, and a stored 0 regresses on any rise
- Opposite shifts past the same bounds record `keep`, every other comparison `unchanged`
- Round bootstraps report intervals alone, as a bootstrap p-value cannot fall below `2 / (B + 1)` and Benjamini-Hochberg needs `p < alpha / m`

Comparisons whose smallest achievable p is at or above `alpha / m`, for m tested metrics in their family, record `insufficient`, and a gated run holding one fails. Each executor computes m from its case list before measuring and runs enough pairs or rounds:
- Paired runs take `n ≥ max(6, ⌊log₂(2m / alpha)⌋ + 1)` pairs
- Stored sampled counts take r rounds per side with `2 / C(2r, r) < alpha / m`

| [INDEX] | [PAIRS] | [TIMED_METRICS] | [ROUNDS] | [SAMPLED_COUNTS] |
| :-----: | :-----: | :-------------: | :------: | :--------------: |
|  [01]   |    6    |        1        |    5     |     Up to 6      |
|  [02]   |    9    |    Up to 12     |    6     |     Up to 23     |
|  [03]   |   10    |    Up to 25     |    7     |     Up to 85     |
|  [04]   |   11    |    Up to 51     |    8     |    Up to 321     |
|  [05]   |   12    |    Up to 102    |    9     |   Up to 1,215    |
|  [06]   |   13    |    Up to 204    |          |                  |

## [04]-[THRESHOLDS]

Gate code holds one threshold set, read by metric name, and executors pass none:

| [INDEX] | [THRESHOLD]         | [VALUE]             | [APPLIES]                                                       |
| :-----: | :------------------ | :------------------ | :-------------------------------------------------------------- |
|  [01]   | `alpha`             | 0.05                | Benjamini-Hochberg level of every family                        |
|  [02]   | `minDeltaRatio`     | 0.05                | Paired timing shift                                             |
|  [03]   | `tailRatio`         | 0.10                | Paired P90 shift                                                |
|  [04]   | In-process floor    | 1 ns                | Batched timers: Criterion, Google Benchmark, BDN                |
|  [05]   | GPU floor           | 2 timebase ticks    | `gpu_ns`, `pass_<label>_ns`, ticks of `queryTimestampFrequency` |
|  [06]   | Process floor       | 1 ms                | `hyperfine` rows, CLI harnesses, host sessions                  |
|  [07]   | Instruction slack   | 1%                  | `instructions`, `type_*` counts, exact or sampled               |
|  [08]   | Exact count slack   | 0                   | Allocation and ARC counts and bytes of exact sources            |
|  [09]   | Sampled count slack | 5%                  | Sampled allocation, collection, syscall, cache counts           |
|  [10]   | Footprint slack     | 5% and 1 page       | `footprint_bytes`, one VM page of the host                      |
|  [11]   | Resident slack      | 5% and 4 MiB        | `resident_peak_bytes`                                           |
|  [12]   | P-core floor        | `p_core_ratio` 0.98 | Single-threaded samples on Apple silicon                        |

Threshold rules:
- `p_core_ratio` is `ri_pcycles / ri_cycles`, and a single-threaded sample below the floor refuses the run
- E-core cycles retire less work than P-core cycles, so an E-core share biases time toward a false shift
- Parallel cases record `p_core_ratio` in `host` without the floor, as a pool spanning both core kinds never reaches it
- Harnesses that cannot read `ri_pcycles` (hyperfine, package-benchmark) run at `QOS_CLASS_USER_INTERACTIVE` and record the floor as unchecked
- Suites raise `minDeltaRatio` only with an A/A paired run (one build on both sides) in the ledger showing a spread above 5%
- Retained bytes (`live_bytes`, `retain_release_delta`) take zero tolerance in every class

## [05]-[BASELINE_KEY]

Stored baselines hold count series alone, at `tests/benchmarks/baselines/<ecosystem>/<host>/<toolchain>/<suite>.json`:
- `<host>` is `<platform>-<arch>-<cores>` with cores per perf level (`darwin-arm64-12p4e`, `linux-x64-4`), and `-<gpu>-<n>c` for GPU count metrics
- GPU identity is `MTLDevice.name` with IORegistry `gpu-core-count`, as one GPU name covers more than one core count
- `<toolchain>` names compiler or runtime and build (`rustc-<version>-<commit8>`), as a toolchain update moves counts
- Files record CPU model, ISA feature digest, cache sizes, toolchain build, and harness versions inside `host`
- PMU `instructions` comparisons refuse a differing ISA feature digest, as runtime dispatch picks code by CPU feature
- CPU model stays out of the key, as hosted pools mix models and stored counts depend on features, not model
- Gated runs without a baseline at their key fail and name `-c update`, so a toolchain update records its baseline explicitly

Toolchain identity per ecosystem:

| [INDEX] | [ECOSYSTEM] | [IDENTITY]                                                                     |
| :-----: | :---------- | :----------------------------------------------------------------------------- |
|  [01]   | Rust        | `rustc -vV` release and commit hash, `criterion` and `gungraun` lock versions  |
|  [02]   | C++         | Compiler `--version`, vcpkg baseline, Google Benchmark version                 |
|  [03]   | .NET        | `RuntimeVersion`, `BenchmarkDotNetVersion`, SDK version                        |
|  [04]   | Swift       | `apple-toolchain` identity (Xcode and SDK build), package-benchmark version    |
|  [05]   | TypeScript  | Node and V8 versions, Vitest and tinybench versions                            |
|  [06]   | Python      | Interpreter build (`sys.version`, GIL, JIT, optimizations), Blender build hash |
|  [07]   | Shell       | `hyperfine` version and each measured program's version                        |
|  [08]   | Java        | JDK build, JMH version, Ghidra version                                         |

Measured runs on a Mac refuse to start or finish outside nominal conditions, recorded in `host` and kept out of the key:
- Power source is AC (`IOPSGetProvidingPowerSourceType`), and Low Power Mode is off (`NSProcessInfo.lowPowerModeEnabled`)
- `NSProcessInfo.thermalState` reads nominal before the first round and after the last
- `pmset -g` `powermode` is recorded, and a paired run keeps one mode for both sides

## [06]-[LEDGER]

`tests/benchmarks/ledger/decision.tsv` is the decision log, one row per compared metric:

| [INDEX] | [COLUMN]                 | [HOLDS]                                                            |
| :-----: | :----------------------- | :----------------------------------------------------------------- |
|  [01]   | `timestamp`, `commit`    | Run time and head commit                                           |
|  [02]   | `base_commit`            | Merge base of a paired run, baseline commit of a stored comparison |
|  [03]   | `mode`                   | `paired` or `stored`                                               |
|  [04]   | `ecosystem`, `suite`     | Executor ecosystem (`metal`, `rhino`, `blender` for hosted suites) |
|  [05]   | `benchmark`, `metric`    | Case id and canonical metric name                                  |
|  [06]   | `host`, `toolchain`      | Key segments of [05]-[BASELINE_KEY]                                |
|  [07]   | `n`                      | Pairs, rounds per side, or 1 for exact counts                      |
|  [08]   | `baseline`, `candidate`  | Medians                                                            |
|  [09]   | `delta_pct`              | Hodges-Lehmann shift or median change                              |
|  [10]   | `lower_pct`, `upper_pct` | Interval of the shift                                              |
|  [11]   | `p_value`, `q_value`     | Raw and Benjamini-Hochberg adjusted p                              |
|  [12]   | `decision`               | `keep`, `revert`, `unchanged`, or `insufficient`                   |
|  [13]   | `reason`                 | Regression or refusal reason                                       |

Storage rules:
- Ledger rows hold no raw samples, as a TSV of medians feeds no rank test and per-sample rows grow without bound
- Count baselines hold every round's values, as the round-median test reads them
- Timing samples stay in the run's `Suite` file under `.artifacts/bench/<ecosystem>/<suite>/`, kept by CI as a run artifact
- Baselines change only under `-c update`, through the ratchet that refuses a looser baseline than `HEAD` holds unless forced
- Gated runs refuse benchmarks absent from the baseline and a changed `digest`, as either means a workload the baseline never measured

## [07]-[METRIC_NAMES]

Ledger names are snake_case, end in their unit (`_ns`, `_bytes`, `_nj`), and mean one quantity in every language. Counts carry no unit suffix and name the counted event, plural or with `_count`. Names hold no `.`, as package-benchmark export file names split on it, and no `_per_iter` or `_per_sec`, as every metric is per operation:

| [INDEX] | [METRIC]                                                | [QUANTITY]                                                  | [CLASS]          |
| :-----: | :------------------------------------------------------ | :---------------------------------------------------------- | :--------------- |
|  [01]   | `wall_ns`, `cpu_ns`                                     | Wall and CPU time of one operation                          | Timing           |
|  [02]   | `gpu_ns`                                                | GPU interval of one operation's submission                  | Timing           |
|  [03]   | `encode_ns`, `schedule_ns`, `pass_<label>_ns`           | Metal encode, scheduling, and pass intervals                | Timing           |
|  [04]   | `cycles`, `energy_nj`                                   | CPU cycles and energy of one operation                      | Timing           |
|  [05]   | `instructions`                                          | Instructions the operation's threads retire                 | Exact or sampled |
|  [06]   | `alloc_count`, `alloc_bytes`, `realloc_count`           | Heap allocations, bytes, and reallocations of one operation | Exact or sampled |
|  [07]   | `peak_bytes`, `live_bytes`                              | Heap high-water above entry, bytes retained                 | Exact or sampled |
|  [08]   | `footprint_bytes`, `resident_peak_bytes`                | Footprint interval peak, process resident peak              | Sampled          |
|  [09]   | `footprint_growth_bytes`                                | Footprint retained across a measured stage                  | Sampled          |
|  [10]   | `gc_collections`, `gen<n>_collections`                  | Collections per operation, per generation where kept        | Sampled          |
|  [11]   | `retain_count`, `release_count`                         | ARC events per operation                                    | Exact            |
|  [12]   | `syscalls`, `context_switches`                          | Kernel round trips                                          | Sampled          |
|  [13]   | `read_bytes`, `written_bytes`                           | Physical I/O                                                | Sampled          |
|  [14]   | `cache_misses`, `branch_misses`                         | PMU events                                                  | Sampled          |
|  [15]   | `exceptions`, `type_count`, `type_instantiations`       | Thrown exceptions, type-check counts                        | Exact            |
|  [16]   | `gpu_allocated_bytes`                                   | `MTLDevice.currentAllocatedSize` growth                     | Exact            |
|  [17]   | `retain_release_delta`                                  | ARC retains left unbalanced                                 | Exact            |
|  [18]   | `work_items`, `lock_contentions`                        | Thread pool items and lock contentions                      | Sampled          |
|  [19]   | `external_live_bytes`                                   | V8 external memory retained per operation                   | Exact            |
|  [20]   | `render_ns`, `render_sample_ns`                         | Blender render time, per frame and per sample               | Timing           |
|  [21]   | `render_peak_bytes`                                     | Render device memory peak                                   | Sampled          |
|  [22]   | `undo_bytes`, `datablock_count`                         | Blender session undo memory, datablocks                     | Sampled, exact   |
|  [23]   | `intermediate_rows`, `rows_scanned`                     | DuckDB operator rows                                        | Exact            |
|  [24]   | `buffer_peak_bytes`, `spilled_bytes`, `temp_peak_bytes` | DuckDB buffer, spill, and temp peaks                        | Sampled          |

Tools keep their own member names in code, and each decoder maps them:
- Criterion `time` -> `wall_ns`, Tango sample pairs -> `wall_ns` pairs, Callgrind `Ir` -> `instructions`
- Google Benchmark `real_time` -> `wall_ns`, or `gpu_ns` for a `/manual_time` run, `cpu_time` -> `cpu_ns`
- Google Benchmark `allocs_per_iter` -> `alloc_count`, `max_bytes_used` -> `peak_bytes`
- Google Benchmark `total_allocated_bytes` and `net_heap_growth` divided by `memory_iterations` -> `alloc_bytes`, `live_bytes`
- Google Benchmark user counters take canonical names, per-operation counts with `kAvgIterations` (`instructions`, `cycles`) and per-case peaks with `kAvgThreads` (`footprint_bytes`)
- BenchmarkDotNet `Workload` `Actual` measurements -> `wall_ns`, `BytesAllocatedPerOperation` -> `alloc_bytes`
- BenchmarkDotNet Full JSON `Memory.Gen0Collections` divided by `Memory.TotalOperations` -> `gen0_collections`
- Rasm diagnosers give `IMetricDescriptor.Id` the canonical name (`instructions`, `footprint_bytes`, `gpu_ns`)
- `package-benchmark` `wallClock` -> `wall_ns`, `cpuTotal` -> `cpu_ns`, `mallocCountTotal` -> `alloc_count`, `mallocBytesCount` -> `alloc_bytes`
- `package-benchmark` `memoryLeakedBytes` -> `live_bytes`, `peakMemoryResident` -> `resident_peak_bytes`, `contextSwitches` -> `context_switches`
- Swift custom metrics hold the canonical raw name behind a lowerCamelCase member (`BenchmarkMetric.gpuNs` named `gpu_ns`)
- `tinybench` latency -> `wall_ns`, `tsc` `Types` and `Instantiations` -> `type_count` and `type_instantiations`
- `pytest-benchmark` `stats.data` -> `wall_ns`, and `extra_info` keys take canonical names
- `hyperfine` `time_wall_clock` -> `wall_ns`, `time_cpu` -> `cpu_ns`, `memory_peak_resident` -> `resident_peak_bytes`, `cpu_cycles` -> `cycles`
- JMH `avgt` primary metric -> `wall_ns`, `gc.alloc.rate.norm` -> `alloc_bytes`, `perfnorm` events -> `instructions`, `cycles`
- Rates a tool derives (`throughput`, `items_per_second`, `bytes_per_second`) go to run context, never `Suite` metrics
- Suites measuring a quantity outside the table add its row, with class and slack, before recording its first baseline

## [08]-[HOSTS]

CI lanes per runner, named by `CI_RUNNERS` system where hosted:

| [INDEX] | [RUNNER]                     | [RUNS]                                                        | [GATES]        |
| :-----: | :--------------------------- | :------------------------------------------------------------ | :------------- |
|  [01]   | Hosted `x86_64-linux`        | `smoke` of affected headless projects, exact counts           | Exact counts   |
|  [02]   | Hosted `aarch64-linux`       | PMU counts with `kernel.perf_event_paranoid=2`                | Sampled counts |
|  [03]   | Hosted `aarch64-darwin`, VM  | `smoke` of macOS-only headless projects                       | Nothing        |
|  [04]   | Derby, x86-64 KVM guest      | Nightly x86-64 PMU counts of Rust and C++                     | Sampled counts |
|  [05]   | Owner's Mac, `macbook-hosts` | `paired` per PR on dispatch and weekly, sampled counts, hosts | Timing, counts |

Host facts:
- Hosted x86-64 guests expose no core PMU on most hosts, so `perf_event_open` finds software events alone
- Hosted arm64 guests count instructions, cycles, and branches at `perf_event_paranoid` 2, and the image default refuses an unprivileged open
- Hosted macOS VMs read 0 for `ri_instructions` and `ri_cycles`, as XNU accumulates them outside a hypervisor alone
- Paravirtual GPUs of hosted macOS lack Metal 4, so Metal cases run on the owner's Mac alone
- Derby's vCPUs are shared with other services, so it counts and never times
- Sampled counts outside the PMU rows gate on the owner's Mac, as hosted VM noise moves them past their slack
- Counters a host cannot read fail the case, never recording 0
- Host suites (`metal`, `rhino`, `blender`, `adobe`) carry `metadata.host` and `bench:host`, and run in `host-tests.yml` on their host

## [09]-[LAYOUT]

One benchmark project per library category of `libs/<language>/<category>`, split where a host or toolchain separates work. A language keeps a finer unit where its build or harness fixes one, and products and hosts keep a project each. Paths sit under `tests/benchmarks/`, support under `tests/support/`:

| [INDEX] | [LANGUAGE] | [PROJECT]                | [PATH]                                  | [SUPPORT]                     |
| :-----: | :--------- | :----------------------- | :-------------------------------------- | :---------------------------- |
|  [01]   | Rust       | `rasm-bench-<category>`  | `rust/<category>/`                      | `rust/bench`                  |
|  [02]   | C++        | `<library target>-bench` | `cpp/<category>/<package>/`             | `cpp/bench`                   |
|  [03]   | .NET       | `<Assembly>.Benchmarks`  | `dotnet/<category>/<Assembly>/`         | `dotnet/Rasm.Benchmarking`    |
|  [04]   | Swift      | `<Library>Benchmarks`    | `swift/Benchmarks/<Library>Benchmarks/` | `swift/BenchmarkSupport`      |
|  [05]   | TypeScript | `@rasm/bench-<category>` | `typescript/libraries/<category>/`      | `typescript/bench`            |
|  [06]   | Python     | `rasm-bench-<category>`  | `python/libraries/<category>/`          | `python/testing/bench.py`     |
|  [07]   | Shell      | `@rasm/bench-commands`   | `shell/commands/`                       | `typescript/bench/command.ts` |

Layout rules:
- C++ executables, Swift targets, and .NET assemblies are the units their tests already use, and a finer project reruns less on `nx affected`
- Paired runs cover one whole project, so project size sets the cost of a pull request's timing check
- Host projects sit in a folder named for the host (`rhino/`, `blender/`, `adobe/`), and no `hosts/` level exists
- Metal cases sit in the project of the language encoding the work, and `docs/benchmarks/metal.md` owns their GPU rules
- Support code shared by 2 or more projects of a language sits in that language's support unit, named in its own paradigm

Language guides share one section order: `[01]-[PACKAGES]`, `[02]-[LAYOUT]`, `[03]-[WORKLOADS]`, `[04]-[MEASUREMENTS]`, `[05]-[INTEGRATION]`, `[06]-[PATTERNS]`. Guides for a language without a suite take `[01]-[VERDICT]`, `[02]-[TRIGGERS]`, `[03]-[DIAGNOSIS]`, `[04]-[SUITE_FORM]`.

## [10]-[READERS]

Each tool's reader decodes its raw export into one `Suite`, mapping names by [07]-[METRIC_NAMES] and classes by [01]-[METRIC_CLASSES]. Readers outside an Nx executor (`hyperfine`, CLI harnesses) sit beside `pytest.ts` in the gate library, and harness projects call one shared gate CLI helper.

`Hyperfine.entries` in `hyperfine.ts`, beside `Pytest`, decodes `hyperfine --export-json` output for `@rasm/bench-commands` and `@rasm/bench-nx`:
- Exports with a `schema_version` other than 2 refuse the run
- Each `results` row becomes one benchmark named by `name` (the `--command-name`), else `command`
- Each `measurements` row gives one sample per field, mapped by [07]-[METRIC_NAMES], seconds scaled to nanoseconds
- `time_user`, `time_system`, `cache_references`, and `summary` stay out of the `Suite`
- Runs with a non-zero `exit_code` fail their benchmark, and a field missing from one run fails the case
- Series take the process floor, and `nx/session.ts` drops its own `Measurements` schema for this reader
