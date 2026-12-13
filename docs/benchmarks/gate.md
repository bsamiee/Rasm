# [BENCHMARK_GATE]

## [01]-[METRIC_CLASSES]

| [INDEX] | [CLASS]       | [DEPENDS_ON]                        | [COMPARE_WITH]       |
| :-----: | :------------ | :---------------------------------- | :------------------- |
|  [01]   | Exact count   | Code, workload, toolchain           | Stored count         |
|  [02]   | Sampled count | Kernel, JIT, allocator, work pool   | Stored round medians |
|  [03]   | Timing        | Clock, thermal state, caches, load  | Paired session        |

- Classify the observation at its source. Event counts are exact when the instrumentation and workload repeat to the unit.
- Treat process-wide allocation, counter interrupts, and scheduled work as sampled. Repeated equal observations alone establish neither exactness nor independence.
- Pair wall, CPU, GPU, cycle, and energy observations with the other build from the same session.
- Keep derived rates, placement measures, and accuracy in run context. An oracle compares the workload's result with an independent expectation.

## [02]-[PAIRED_SESSIONS]

1. Prepare the merge-base and head builds under one toolchain. Include dependency preparation in the cached tree's identity and publish the tree after it succeeds.
2. Alternate process order by pair: base then head, followed by head then base. Retain each pair in acquisition order.
3. Match cases by workload identity and metrics by quantity, compatible unit, polarity, and sampling contract. Refuse loss of base coverage.
4. Use a round's per-operation median as its observation. Reuse batch size across builds when it changes the observed operation.
5. Concurrent barrier sampling suits single-threaded compute with an idle performance core per process. Alternate fresh processes for parallel or memory-bound cases.

## [03]-[STATISTICS]

| [INDEX] | [COMPARISON]   | [OBSERVATION]              | [TEST]                  | [MINIMUM_TWO_SIDED_P] |
| :-----: | :------------- | :------------------------- | :---------------------- | :-------------------- |
|  [01]   | Paired timing  | Log ratio of paired medians | Wilcoxon signed-rank   | `2 / 2ⁿ`            |
|  [02]   | Paired P90     | Log ratio of paired P90s    | Wilcoxon signed-rank   | `2 / 2ⁿ`            |
|  [03]   | Sampled count  | Median of each fresh process | Mann-Whitney rank sum | `2 / C(2r, r)`      |
|  [04]   | Exact count    | One reproducible observation | Tolerance             |                       |

- Apply Benjamini-Hochberg once over every statistical test in a gate call. Include a P90 test when each paired round retains at least ten values.
- Choose the family and significance level before collecting it. Allow for every eligible median and P90 when sizing acquisition.
- Acquire `n ≥ max(6, ⌊log₂(2m / alpha)⌋ + 1)` pairs or enough balanced count rounds for `2 / C(2r, r) < alpha / m`, for a family of size `m`.
- When discovery needs a measured process, use it as the first round. Bound the remaining work from its metric inventory.
- Omit equal signed differences from the rank test and retain them in the shift estimate. A changed series can need more pairs when equal observations leave too few signs.
- Use exact label or sign permutations for small samples, assigning average ranks to ties. Use the normal approximation for large samples.
- Record insufficient resolution or invalid observations as a failed gate. Within-process repetitions and bootstrap replicates add no independent observations.
- Estimate paired shift with the median of Walsh averages and report the interval at the nominal confidence level. Judge that shift from adjusted significance and the applicable tolerance.

## [04]-[TOLERANCE]

- Apply both relative and absolute floors to a timed shift. Use the timer's unit and resolution for the absolute floor.
- Set count tolerances for the instrument. Retired instructions, sampled allocation, and resident memory have different error sources.
- Judge strict retained-resource invariants by the worst observation. A median can hide one leak.
- Apply the same threshold to improvements and regressions. Use an A/A run to justify increasing a tolerance.

## [05]-[BASELINES]

- Key a count baseline by ecosystem, machine profile, toolchain, and complete suite. Record the measured host and instrumentation metadata with the samples.
- Preserve ISA feature identity for retired instructions when runtime dispatch selects code by CPU features.
- Store count series and fresh-process boundaries. Keep timing observations in artifacts for the paired run.
- Update a baseline explicitly. Retain prior samples when a shift stays within tolerance and refuse loosening unless the caller explicitly resets the baseline.
- Require matching workload digests and coverage to use a held baseline. Record an intentional workload change as a new baseline.

## [06]-[LEDGER]

- Record head and comparison commits, comparison mode, case, metric, statistic, unit, number of observations, shift, interval, p, q, and decision.
- Leave probability fields empty for exact count comparisons. Leave unavailable intervals empty.
- Keep one row per test and preserve raw observations in the run artifact or count baseline.

## [07]-[METRIC_NAMES]

Use a canonical per-operation quantity throughout decode, comparison, and reporting.

| [INDEX] | [METRIC]                        | [MEANING]                                       |
| :-----: | :------------------------------ | :---------------------------------------------- |
|  [01]   | `wall_ns`, `cpu_ns`, `gpu_ns` | Wall, CPU, or GPU time                          |
|  [02]   | `cycles`, `energy_nj`            | Cycles or energy                                |
|  [03]   | `instructions`                  | Retired instructions                            |
|  [04]   | `alloc_count`, `alloc_bytes`     | Heap allocation events and bytes                |
|  [05]   | `peak_bytes`, `live_bytes`       | Heap high-water above entry and retained bytes   |
|  [06]   | `footprint_bytes`               | Physical footprint within the measured interval |
|  [07]   | `resident_peak_bytes`           | Resident high-water mark of the process          |

## [08]-[HOSTS]

- Acquire timing pairs on one host with steady power, thermal, and core placement conditions.
- Use hardware counters only where the host exposes them. An unavailable reading fails a metric that requires it.
- Compare sampled counters on homogeneous hosts and prefer exact counts for shared virtual machines.

## [09]-[SUITES]

- Share one gate and one metric reader per harness. Keep workload, oracle, and fixture lifetime with the suite owning the operation.
- Split suites by executable or host where discovery and runtime already impose that boundary.
- Check that the raw report covers every selected case and metric before computing its verdict.
