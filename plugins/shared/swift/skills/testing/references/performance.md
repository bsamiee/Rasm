# [PERFORMANCE]

Counts of work (comparisons, allocations, instructions) decide a regression on any machine, and time decides one only on a machine left alone. Snippets test example code: `firstIndex(below:where:)` is a binary search, and `distinct` drops repeated values.

## [01]-[COUNTS]

Functions taking a closure let an ordinary test count its calls and hold an algorithm to its complexity:

```swift
@Test(arguments: [1, 1_000, 1_000_000]) func searchProbesOncePerHalving(count: Int) {
    let probes = Atomic(0)
    let index = firstIndex(below: count) {
        probes.wrappingAdd(1, ordering: .relaxed)
        return $0 < count / 3
    }
    #expect(index == count / 3)
    #expect(probes.load(ordering: .relaxed) <= Int.bitWidth - count.leadingZeroBitCount)
}
```

- Sizes lie far apart, as a linear search passes a bound tested at 10 elements alone
- Bounds come from the algorithm (one probe per halving), where a count copied from a run fails on each harmless change
- Copies show in the same way: a key type with a counting `==` or `hash(into:)` counts what a collection does to it
- Code with no closure to count takes a benchmark on `.mallocCountTotal` and `.instructions`

## [02]-[BENCHMARKS]

`Benchmark` targets build in release mode, outside every test target, and check stored thresholds:

```swift
let benchmarks: @Sendable () -> Void = {
    let thresholds: [BenchmarkMetric: BenchmarkThresholds] = [.instructions: .init(relative: [.p90: 2]), .mallocCountTotal: .strict]
    let configuration = Benchmark.Configuration(metrics: [.instructions, .mallocCountTotal], scalingFactor: .kilo, thresholds: thresholds)
    [1_000, 2_000, 4_000].forEach { count in
        Benchmark("distinct-\(count)", configuration: configuration) { benchmark, values in
            benchmark.scaledIterations.forEach { _ in blackHole(distinct(values)) }
        } setup: {
            (0..<count).map { $0 % 97 }
        }
    }
}
```

```sh
swift package --allow-writing-to-package-directory benchmark thresholds update --ignore-threshold-updates-within-tolerance
swift package --allow-writing-to-package-directory benchmark thresholds update --relative --range --run-count 10
swift package benchmark thresholds check
swift package benchmark thresholds check <baseline> --skip-loading-benchmark-targets
swift package benchmark --format histogramSamples --path <dir>
```

- `setup:` runs outside the measurement and passes its value in, so a benchmark measures no input construction
- `blackHole` keeps a result alive, and work with an unused result is optimized away
- Sizes doubling across one set of benchmarks show growth: instructions doubling are linear, and quadrupling are quadratic
- `.scaledIterations` repeats work shorter than the cost of one measurement, and reported values are per `scalingFactor` block
- `thresholds update` stores each `.p90` value of each metric, and `check` applies the tolerance of the code's `thresholds:` to it
- `--ignore-threshold-updates-within-tolerance` keeps each stored value a new run falls within tolerance of, so small moves never drift it
- `--relative --range` store `base` with `tolerancePercentage` and `min` with `max`, widened over `--run-count` runs, and replace code tolerances
- `--skip-loading-benchmark-targets` checks a stored baseline against relative or range thresholds without building the targets
- `check` exits 2 for a regression and 4 for improvements alone, so a faster change updates its thresholds in the same commit
- `check` passes a benchmark without a stored file in silence beside others that have one, so adding a benchmark runs `update`
- Names hold no space and no slash, as `update` writes each as `_` in a file name, where `check` then finds no file
- Instruction counts differ between compilers and processors, so thresholds belong to one toolchain and one machine type
- `histogramSamples` writes `<baseline>.<target>.<name>.<metric>.histogram.samples.tsv`, a `<metric> <unit>` header over one sample a line
- Gates outside the plugin compare those samples with baselines committed per platform and architecture
- `.mallocCountTotal` and retain counts hold across machines, and continuous integration on shared runners checks them alone
- `BENCHMARK_DISABLE_MALLOC_INTERPOSER=1` builds a benchmark without its replaced allocator, for a sanitizer or a profile taken in Xcode

## [03]-[COMPARISON]

`baseline` stores whole distributions of one machine, which fits a change under review:

```sh
swift package --allow-writing-to-package-directory benchmark baseline update before
swift package benchmark baseline compare before
```

- Both sides run on one machine in one sitting, and a difference inside the spread of an unchanged rerun is no result
- Wall time reads at `.p50` with its `.p90` beside it, as a mean moves with one slow run
- GPU work reads `gpuStartTime` and `gpuEndTime` of its commit feedback, as wall time includes queueing

## [04]-[XCTEST_METRICS]

`XCTestCase.measure` fits what a package benchmark cannot start: an app launch, a scroll, or a signpost interval inside a running app:

| [INDEX] | [METRIC]                                        | [MEASURES]                           |
| :-----: | :---------------------------------------------- | :----------------------------------- |
|  [01]   | `XCTApplicationLaunchMetric()`                  | Launch to first frame                |
|  [02]   | `XCTHitchMetric(application:)`                  | Hitches while scrolling or animating |
|  [03]   | `XCTOSSignpostMetric(subsystem:category:name:)` | Interval code marks                  |
|  [04]   | `XCTCPUMetric()`, `XCTMemoryMetric()`           | Instructions, time, physical memory  |

- `measure` runs its block `iterationCount` times and once more, and discards the first
- `[.manuallyStart, .manuallyStop]` in `XCTMeasureOptions.invocationOptions` leaves setup in the block unmeasured
- Baselines belong to one machine's hardware record, and a run on another has none to fail against
- These classes stand in a target and test plan of their own, as a parallel suite beside them changes their result
