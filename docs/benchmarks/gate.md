# [BENCHMARK_GATE]

## [01]-[METRIC_CLASSES]

| [INDEX] | [CLASS]       | [DEPENDS_ON]                       | [COMPARE_WITH]       |
| :-----: | :------------ | :--------------------------------- | :------------------- |
|  [01]   | Exact count   | Code, workload, toolchain          | Stored count         |
|  [02]   | Sampled count | Kernel, JIT, allocator, work pool  | Stored round medians |
|  [03]   | Timing        | Clock, thermal state, caches, load | Paired session       |

- Classify the observation at its source. Event counts are exact when the instrumentation and workload repeat to the unit
- Treat process-wide allocation, interrupt counters, and scheduled work as sampled even when observations repeat
- Pair wall, CPU, GPU, cycle, and energy observations with the other build from the same session
- Keep derived rates, placement measures, and accuracy in run context. An oracle compares the workload's result with an independent expectation

## [02]-[PAIRED_SESSIONS]

1. Prepare both builds under one toolchain. Cache a prepared tree by commit and dependency setup, publishing after setup succeeds
2. Alternate process order by pair: base then head, followed by head then base. Retain each pair in acquisition order
3. Match cases by workload identity and metrics by quantity, compatible unit, polarity, and sampling contract. Refuse loss of base coverage
4. Use a round's per-operation median as its observation. Reuse batch size across builds when it changes the observed operation
5. Use concurrent barriers with an idle performance core per single-threaded process. Alternate processes for shared resources

## [03]-[STATISTICS]

| [INDEX] | [COMPARISON]  | [OBSERVATION]                | [TEST]                | [MINIMUM_TWO_SIDED_P] |
| :-----: | :------------ | :--------------------------- | :-------------------- | :-------------------- |
|  [01]   | Paired timing | Log ratio of paired medians  | Wilcoxon signed-rank  | `2 / 2ⁿ`              |
|  [02]   | Paired P90    | Log ratio of paired P90s     | Wilcoxon signed-rank  | `2 / 2ⁿ`              |
|  [03]   | Sampled count | Median of each fresh process | Mann-Whitney rank sum | `2 / C(2r, r)`        |
|  [04]   | Exact count   | One reproducible observation | Tolerance             |                       |

- Apply Benjamini-Hochberg once over every statistical test in a gate call. Include a P90 test when each paired round retains at least ten values
- Choose the family and significance level before collecting it. Allow for every eligible median and P90 when sizing acquisition
- Acquire `n ≥ max(6, ⌊log₂(2m / alpha)⌋ + 1)` pairs or enough balanced count rounds for `2 / C(2r, r) < alpha / m`, for a family of size `m`
- When discovery needs a measured process, use it as the first round. Bound the remaining work from its metric inventory
- Retain equal differences in the shift estimate and omit them from signed ranks. Size comparisons from the remaining signs
- Use exact label or sign permutations for small samples, assigning average ranks to ties. Use the normal approximation for large samples
- Fail the gate on invalid observations or insufficient independent observations. Repetitions and bootstraps add no rounds
- Estimate paired shift with the median of Walsh averages. Apply adjusted significance and tolerance and record the nominal interval

## [04]-[TOLERANCE]

- Apply both relative and absolute floors to a timed shift. Use the timer's unit and resolution for the absolute floor
- Set count tolerances for the instrument. Retired instructions, sampled allocation, and resident memory have different error sources
- Judge strict retained-resource invariants by the worst observation. A median can hide one leak
- Apply the same threshold to improvements and regressions. Use an A/A run to justify increasing a tolerance

## [05]-[BASELINES]

- Store count baselines under `baselines/` of the nearest `benchmarks` folder holding the project, and measure a project outside one ungated
- Key count baselines by ecosystem, machine profile, toolchain, and complete suite. Store instrumentation metadata with samples
- Preserve ISA feature identity for retired instructions when runtime dispatch selects code by CPU features
- Store count series and fresh-process boundaries. Keep timing observations in artifacts for the paired run
- Update baselines explicitly. Retain prior samples within tolerance and refuse loosening without an explicit reset
- Require matching workload digests and coverage to use a held baseline. Record an intentional workload change as a new baseline

## [06]-[LEDGER]

- Append rows to `ledger/decision.tsv` of the `benchmarks` folder holding the project
- Record head and comparison commits, comparison mode, case, metric, statistic, unit, number of observations, shift, interval, p, q, and decision
- Leave probability fields empty for exact count comparisons. Leave unavailable intervals empty
- Keep one row per test and preserve raw observations in the run artifact or count baseline

## [07]-[METRIC_NAMES]

Use a canonical per-operation quantity throughout decode, comparison, and reporting:
- Names are `snake_case` with a unit suffix (`_ns`, `_bytes`, `_nj`), counts plural or `_count`, one name per quantity in every language
- Names hold no dot, `_per_iter`, or rate token (`_per_sec`, `throughput`, `ops`), as rates are run context and never a gated metric
- Decoders map tool-native names and member-case custom metrics (`gpuNs` -> `gpu_ns`) to these names

| [INDEX] | [METRIC]                      | [MEANING]                                       |
| :-----: | :---------------------------- | :---------------------------------------------- |
|  [01]   | `wall_ns`, `cpu_ns`, `gpu_ns` | Wall, CPU, or GPU time                          |
|  [02]   | `cycles`, `energy_nj`         | Cycles or energy                                |
|  [03]   | `instructions`                | Retired instructions                            |
|  [04]   | `alloc_count`, `alloc_bytes`  | Heap allocation events and bytes                |
|  [05]   | `peak_bytes`, `live_bytes`    | Heap high-water above entry and retained bytes  |
|  [06]   | `footprint_bytes`             | Physical footprint within the measured interval |
|  [07]   | `resident_peak_bytes`         | Resident high-water mark of the process         |

## [08]-[HOSTS]

- Acquire timing pairs on one host with steady power, thermal, and core placement conditions
- Use hardware counters only where the host exposes them. An unavailable reading fails a metric that requires it
- Compare sampled counters on homogeneous hosts and prefer exact counts for shared virtual machines

## [09]-[SUITES]

- Share one gate and one metric reader per harness. Keep workload, oracle, and fixture lifetime with the suite owning the operation
- Split suites by executable or host where discovery and runtime already impose that boundary
- Check that the raw report covers every selected case and metric before computing its verdict
