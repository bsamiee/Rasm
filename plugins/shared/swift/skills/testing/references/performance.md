# [PERFORMANCE]

Microbenchmarking in Release (`-O`) via `ordo-one/benchmark`, Metal 4 `MTL4CounterHeap` GPU profiling, machine-independent operation count oracles in CI, and dedicated `XCTest` `XCTMetric` performance plans. Use `../SKILL.md` for functional unit and async tests.

## [01]-[PACKAGE_BENCHMARK_AND_RUNTIME_HOOKS]

Executable benchmark targets using `Benchmark` (`package-benchmark`) measure deterministic wall-clock quantiles, heap allocations (`MallocInterposer`), instructions retired, and `SwiftRuntimeHooks` ARC traffic in Release mode:

```swift
func runDecodeBenchmark(payload: RawSpan) {
    let checksum = payload.withUnsafeBytes { bytes in
        unsafe bytes.reduce(UInt8(0), ^)
    }
    blackHole(checksum)
}
```

- Pass computed results into top-level `blackHole(_:)` from `Benchmark` so Release `-O` dead-code elimination never elides benchmarked work
- Gate CI regressions on deterministic `.mallocCountTotal`, `.retainCount`, `.releaseCount`, `.instructions`, and `.allocatedResidentMemory`
- Enforce P90 wall-clock thresholds strictly on controlled local hardware; hosted CI runners share noisy hypervisors
- Scale input sizes cleanly (`.micro`, `.kilo`, `.mega`) across benchmark cases to detect accidental `O(n^2)` regressions early

## [02]-[METAL4_GPU_PROFILING]

Hardware GPU passes measure frame and compute pass timings asynchronously using Metal 4 counter heaps rather than synchronous `waitUntilCompleted()` CPU timers:
- Sample pass start/end timestamps into `MTL4CounterHeap` via `MTL4CommandBuffer` write counter commands
- Calibrate CPU/GPU clock domains with `MTLDevice.sampleTimestamps()` when aligning GPU execution spans against `OSSignposter` intervals
- Assert hardware invariants (`MTLBuffer` bandwidth, occupancy, zero heap churn) in dedicated Metal benchmark targets

## [03]-[DETERMINISTIC_COST_ORACLES]

Functional CI tests catch algorithmic regressions deterministically on every runner by counting predicate/callback invocations and checking scaling ratios (`n` vs `k * n`) or post-warmup `malloc_zone_statistics` allocations inside isolated `ExitTest` processes:

```swift
@Test func reverseScannerReadsBoundedPrefixRegardlessOfLength() {
    let counts = [100, 10_000].map { totalLines in
        var visited = 0
        _ = (0..<totalLines).reversed().prefix(10).filter { _ in
            visited += 1
            return true
        }
        return visited
    }
    #expect(counts == [10, 10])
}
```

## [04]-[XCTEST_METRICS_AND_PLANS]

Where Xcode `.xcbaseline` tracking is required, keep `XCTestCase` subclasses in an isolated `<Module>PerformanceTests` target referenced by a dedicated `.xctestplan`:

| [INDEX] | [METRIC]                                        | [MEASURES]                             |
| :-----: | :---------------------------------------------- | :------------------------------------- |
|  [01]   | `XCTClockMetric()`                              | Monotonic wall time                    |
|  [02]   | `XCTCPUMetric(limitingToCurrentThread: true)`   | Instructions retired, cycles, CPU time |
|  [03]   | `XCTMemoryMetric()`                             | Physical and peak memory               |
|  [04]   | `XCTOSSignpostMetric(subsystem:category:name:)` | Signpost interval duration             |

- Never mix `XCTestCase` performance classes into functional Swift Testing targets; keep functional CI runs separate from baseline benchmarks
- Use `[.manuallyStart, .manuallyStop]` in `XCTMeasureOptions.invocationOptions` when per-iteration fixture setup must sit unmeasured
- Reserve `XCTApplicationLaunchMetric` and `XCTHitchMetric` strictly for XCUI application testing bundles
