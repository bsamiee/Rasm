# [PERFORMANCE]

Counts of work (comparisons, allocations, instructions) decide a regression on any machine with one toolchain, and time decides one only on a machine left alone. Snippets test example code: `firstIndex(below:where:)` is a binary search, `distinct` drops repeated values, and `MeasurementMode` and `trapping(_:)` belong to the repository's benchmark support package.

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

`Benchmark` targets build in release mode, outside every test target, and take their metrics, units, and iteration policy from the mode the run selects:

```swift
let benchmarks: @Sendable () -> Void = {
    let mode = MeasurementMode.current
    mode.install()
    [1_000, 10_000, 100_000].forEach { count in
        Benchmark("distinct", configuration: mode.configuration(tags: ["count": "\(count)"], scaling: .kilo)) { benchmark, values in
            benchmark.scaledIterations.forEach { _ in blackHole(distinct(values)) }
        } setup: {
            let values = (0..<count).map { $0 % 97 }
            precondition(distinct(values).count == 97)
            return values
        }
    }
}
```

```sh
BENCHMARK_MODE=timed swift package --disable-sandbox --scratch-path <scratch> benchmark --target <Target> --format histogramSamples --path <dir>
BENCHMARK_MODE=counted swift package --traits AllocationCounting --scratch-path <scratch>-counted benchmark --target <Target> --format histogramSamples --path <dir>
BENCHMARK_MODE=smoke swift package benchmark --target <Target>
```

- Modes run alone: `timed` (wall and CPU time), `instructions`, `counted` (malloc and ARC), and `smoke` (one iteration, no warmup)
- Package-benchmark's default trait `MallocInterposer` adds a 16-byte header to every allocation while linked, so timing builds leave it out
- Manifests forward it through a trait of their own: `traits: [.trait(name: "MallocInterposer", condition: .when(traits: ["AllocationCounting"]))]`
- `ri_instructions` reads 0 in a virtual machine, and package-benchmark drops zero deltas, so hosted CI records no instructions
- Configurations map every metric to units `.count`, as `.automatic` divides a mean of 10,000 or more by 1,000 and rounds the export
- `setup:` runs outside the measurement, passes its value in, and checks the result once against its oracle
- `blackHole` keeps a result alive, and work with an unused result is optimized away
- `.scaledIterations` repeats work shorter than 10 µs, and reported values are per `scalingFactor` block
- Sizes 10 times apart show growth: instructions rising 10-fold are linear, and 100-fold quadratic
- Errors thrown from a body or `setup:` drop the benchmark while `run` exits 0, so `trapping(_:)` turns a failure into a crash that fails the run
- Names hold no space and no slash, as the export writes each as `_` in a file name
- `throughput` restates `wallClock` per sample, so a configuration lists `wallClock` alone

## [03]-[COMPARISON]

Exports feed the repository's benchmark gate, the one baseline store, through `nx bench <Target>`:
- `histogramSamples` writes `<baseline>.<target>.<name>.<metric>.histogram.samples.tsv`, a `<metric> <unit>` header over one sample a line
- Gate compares each metric with the committed baseline of its platform and architecture and appends one ledger row per metric
- `nx bench <Target> -c update` records a baseline, and a new benchmark passes unrecorded until then
- Timed rounds run the tool again into separate folders, as each round launches every benchmark in a fresh process
- Wall time gates on one machine left alone, and instruction and allocation counts gate for one compiler and SDK
- Package-benchmark's `baseline` and `thresholds` commands and `Thresholds/` folders form a second store, so runs never call them
- GPU work records `gpuEndTime - gpuStartTime` of its commit feedback as a custom `_ns` metric, as wall time includes queueing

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
