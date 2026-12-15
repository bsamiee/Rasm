# [SWIFT_BENCHMARKS]

Guide to package-benchmark suites of Swift libraries under `tests/benchmarks/swift/`.

## [01]-[PACKAGES]

`ordo-one/benchmark` measures time, instructions, allocations, and ARC activity. Its histogram export supplies the samples for the gate.

| [INDEX] | [PACKAGE]                           | [ROLE]                      | [DECISION]                                                        |
| :-----: | :---------------------------------- | :-------------------------- | :---------------------------------------------------------------- |
|  [01]   | `ordo-one/package-benchmark`        | Every gated benchmark       | Used through `benchmark` with `--format histogramSamples` alone   |
|  [02]   | `ordo-one/malloc-interposer`        | Malloc counts and stacks    | Used through trait `MallocInterposer`, in the counted build alone |
|  [03]   | Instruments, `xctrace`              | Attribution of a regression | Used by hand, never a gate                                        |
|  [04]   | `apple/swift-collections-benchmark` | Size-sweep charts           | Rejected, time alone, no allocation or instruction counters       |
|  [05]   | `XCTMetric`, `measure(metrics:)`    | App launch, hitches         | Rejected, see below                                               |
|  [06]   | Hand-written timers                 | Ad hoc harness              | Rejected, a `Date` mean and stddev feed no rank test              |

Package-benchmark behavior the design reads:
- `setup:` runs once before warmup and hands its value to the body, which keeps input construction out of every sample
- `BenchmarkTool` spawns one process per benchmark per run, and `Benchmark.setup` runs inside it before that benchmark
- Iterations follow `warmupIterations` (default 1) until `maxDuration` (1 s) or `maxIterations` (10,000), one observation per measured iteration
- `scalingFactor` sets `benchmark.scaledIterations`, and every metric reports per scaled block
- `blackHole(_:)` and `identity(_:)` are `@_optimize(none)`, the first consuming a result and the second hiding an input from hoisting
- `startMeasurement()` and `stopMeasurement()` move the measured window inside the body, `measurement(_:_:)` records a `.custom` metric
- Metrics outside time take `.automatic` units: export divides a mean of 10,000 or more by 1,000 and rounds (14,600 exports as `15 (K)`)
- `--time-units` reaches `wallClock` and the CPU times alone, and `.custom` metrics count as countable, so they never export as nanoseconds
- `--run-count` reruns the tool into the same export file names, so each round needs its own `--path`
- Errors thrown from a body, `setup:`, or `Benchmark.setup` drop that benchmark from the export, and can leave `run` with exit status 0
- Benchmark processes exiting non-zero or crashing make the tool exit 3 and `swift package` fail

`XCTMetric` stays out of Rasm:
- Suites use Swift Testing alone, and the test plan's strict interop mode refuses XCTest, where `XCTMetric` runs inside `XCTestCase.measure` alone
- `measure` defaults to 5 iterations, whose exact Mann-Whitney test reaches gate.md's `alpha / m` for at most 6 metrics
- Baselines live in `.xcbaselines` per hardware record inside the project, a second store beside `tests/benchmarks/baselines/`
- No metric counts mallocs, frees, or retains, which decide most Rasm regressions

## [02]-[LAYOUT]

```text
tests/benchmarks/swift/
  headless/                       Swift-only and windowless workloads
    Package.swift                 Dependencies and the AllocationCounting trait
    Package.resolved
    Benchmarks/<Suite>/           One executable target per benchmark project
  metal/                          Workloads on a Metal 4 device
    Package.swift
    Package.resolved
    Benchmarks/MetalBenchmarks/
tests/support/swift/
  BenchmarkSupport/              Measurement modes, units, and smoke iteration limits
  TestSupport/                   Framework-free fixtures
```

- Keep targets directly in `Benchmarks/`, the folder `BenchmarkPlugin` uses to find executables
- Name each case `"<Type>.<member>"` for the measured member, and put parameters in `tags` with lowerCamelCase keys and values free of spaces and `/`
- Group readers that share a build and split host workloads into their own package
- Place reusable, framework-free fixture inputs in `TestSupport`. `BenchmarkSupport` links package-benchmark alone
- Declare `AllocationCounting` in each benchmark manifest. Map it to package-benchmark's `MallocInterposer` dependency trait
- Omit `.defaults` from the benchmark dependency's trait set to leave the interposer out of timed and instruction builds
- Keep `.package` dependency traits empty in `BenchmarkSupport`, as SwiftPM unions the traits enabled by all dependents

## [03]-[WORKLOADS]

Benchmarks measure a library operation over representative inputs and sizes that expose changes in growth.
- Inputs come from what Rasm processes: recorded RPC frames, application and command titles, `uchr` layouts, real window sets, screen captures
- Synthetic generators reproduce a recorded distribution (frame mix, title length, diacritics) from a fixed seed
- Sizes span 2 orders of magnitude or more, so a quadratic step shows as a 100-fold gap between rows and a fixed cost as a flat column
- Regimes name the input class that changes the code path (`miss`, `prefix`, `diacritic`, `discontiguous`), each a tag, never one blended input
- Size and regime axes multiply through `product(_:_:)` from Algorithms, so a new axis value joins every case
- Each family includes the worst case a user reaches (100,000 search candidates, 64 tiled windows, 4K surfaces), not only the common one
- Bodies call the library member directly, never a helper of the benchmark's own

Dead-code elimination and constant folding take each result and input out of the optimizer's reach:
- Results pass through `blackHole(_:)`, and a body returning nothing measures nothing once inlined
- Inputs arrive through `setup:`, never as literals or module constants a body captures, which cross-module inlining can fold
- Loops over `benchmark.scaledIterations` read a different element per pass (`inputs[index % inputs.count]`) or pass it through `identity(_:)`
- Async bodies await the whole result (`group.reduce`, `stream.reduce`), so work a task left running counts

Setup, teardown, and correctness stay outside the measured window:
- Input construction, encoders, matchers, sockets, devices, and pipeline states belong in `setup:`
- Per-iteration state that work consumes (a fresh `Broadcast`, a filled `AsyncStream`) precedes `benchmark.startMeasurement()`
- Mutating workloads take a fresh copy before `startMeasurement()`, never the setup value mutated across iterations
- `setup:` checks one result against its oracle (decode of encode equals input, ranked titles hold the query), so a fast wrong result fails

Samples decide a result only in sufficient number and on a quiet machine:
- Iterations land between 10 µs and 10 ms through `scalingFactor`, above clock and `proc_pid_rusage` overhead
- Rounds are separate tool runs, and each starts every benchmark in a new process, so rounds hold layout and address-space variance
- Warmup covers page faults, lazy statics, caches, and pipeline compilation, and a case needing more than 1 iteration states `warmupIterations`
- Exported samples arrive sorted by value, so drift across a run shows only in an Instruments trace

macOS noise sources and their handling on Apple silicon:
- Efficiency cores: macOS places threads by QoS and load, so a busy machine moves benchmark threads there, and the runner holds no other load
- Spotlight, Time Machine, `mds`, and Xcode indexing compete for cores and raise `context_switches` and `syscalls`
- Linux plays no part: every Swift package targets macOS and links AppKit, Metal, or Darwin

## [04]-[MEASUREMENTS]

Modes isolate timing from instrumentation. `smoke` performs one measured iteration without warmup.

Package-benchmark metrics map to `docs/benchmarks/gate.md` names, each in one mode:

| [INDEX] | [NATIVE]                                            | [CANONICAL]                                             | [CLASS] | [MODE]         |
| :-----: | :-------------------------------------------------- | :------------------------------------------------------ | :------ | :------------- |
|  [01]   | `wallClock`, `cpuTotal`                             | `wall_ns`, `cpu_ns`                                     | Timing  | `timed`        |
|  [02]   | Custom metric `gpu_ns`                              | `gpu_ns`                                                | Timing  | `timed`        |
|  [03]   | `instructions`                                      | `instructions`                                          | Sampled | `instructions` |
|  [04]   | `mallocCountTotal`, `mallocBytesCount`              | `alloc_count`, `alloc_bytes`                            | Sampled | `counted`      |
|  [05]   | `memoryLeakedBytes`                                 | `live_bytes`                                            | Sampled | `counted`      |
|  [06]   | `retainCount`, `releaseCount`, `retainReleaseDelta` | `retain_count`, `release_count`, `retain_release_delta` | Sampled | `counted`      |

Metal projects add one suite per built `.metallib`, `pipeline_binary_bytes` of each entry point `metal-tt` translates, compared as a count.

Histogram export preserves units with `.count` and expands samples from buckets with 3 significant digits. Large integer counts remain quantized.

Instrumentation effects include the following.
- Interposer prefixes a 16-byte header to every `malloc`, `calloc`, and `realloc` while linked, counting or not, moving small blocks up one size class
- ARC metrics swap the runtime's retain, release, and object-allocation pointers for counting adapters and disable its fast path while measuring
- `instructions` read `ri_instructions` through `proc_pid_rusage`, process-wide, with the clock and counter read cost subtracted
- `instructions` in one mode with `wallClock` put one `proc_pid_rusage` call inside each wall-clock sample, so they run apart
- XNU accumulates instructions and cycles only on hardware outside a hypervisor, and package-benchmark drops deltas of 0
- Malloc, free, and ARC counts sum every thread, so a benchmark with background work (Dispatch, a server task) marks them sampled

Cache misses, branch mispredictions, and cycles stay with Instruments: package-benchmark reads no per-process counter beyond `ri_instructions`, and the CPU Counters template records them per run. Use `docs/benchmarks/metal.md` for GPU timing, warm state, capture boundaries, and GPU cases.

Attribution of a regression runs the benchmark executable directly, which package-benchmark treats as a debug run of every benchmark matching `--filter`:
- `BENCHMARK_MODE=timed xctrace record --template 'Time Profiler' --launch -- <bin>/<Library>Benchmarks --filter '<regex>'` profiles one family
- `--template 'Allocations'` shows allocation lifetimes the counted mode only counts
- `--template 'Metal System Trace'` shows encoder and GPU timelines of a `metal` target
- Points of Interest show each benchmark interval from its signposts, and `xctrace export --xpath` over table `os-signpost-interval` reads them as XML

## [05]-[INTEGRATION]

Use [Benchmark gate](gate.md) for comparison policy and baseline storage.

`@rasm/nx-swift` infers a project for each benchmark executable. A `bench` target runs without caching or parallelism. Linkage to Metal or a shader target assigns the Metal host.

| [INDEX] | [CONFIGURATION] | [RUNS]                                   |
| :-----: | :-------------- | :--------------------------------------- |
|  [01]   | Default         | Instructions, counted, and timed rounds  |
|  [02]   | `update`        | Same measurements with baseline update   |
|  [03]   | `smoke`         | One wall-clock sample per selected case  |
|  [04]   | `stacks`        | Counted build with `--allocation-stacks` |

- Use `nx bench <Suite> -c smoke` for hosted headless CI and the dedicated Metal host for GPU workloads
- Run timed rounds on a quiet host, and keep release optimization and toolchain settings fixed between runs
- `BENCHMARK_MODE` selects metrics, and counted and stacks runs use `--traits AllocationCounting` with a separate scratch path
- Each invocation writes `histogramSamples` exports into its own directory. Nx maps native metric names and groups timed rounds
- Export rows use `<run>.<target>.<name>.<metric>.histogram.samples.tsv` with a header followed by integer samples
- Nx rejects scaled headers, omitted required metrics, duplicate metrics, and metrics missing from any round of their mode
- Native failures reported in the benchmark output fail the Nx target even when `swift package benchmark` exits zero
- GPU identity enters the baseline key for Metal projects

## [06]-[PATTERNS]

Set the common mode once when registering benchmarks. Add GPU time to the configuration of the cases that record a real GPU submission.

```swift
let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Measurement.current.configuration()
    Benchmark("SearchMatcher.ranked", configuration: .init(tags: ["candidates": "1000"])) { _, fixture in
        blackHole(fixture.matcher.ranked(fixture.candidates, limit: 25, candidate: Optional.some))
    } setup: {
        SearchCorpus.fixture(count: 1_000)
    }
}
```

`SearchCorpus.fixture` assembles inputs and checks that they exercise the advertised query regime.

- Derive per-case tags from fixture parameters. Build fresh consumed state before `startMeasurement()`
- Use `blackHole(_:)` on measured results and `identity(_:)` when the optimizer could hoist a repeated input
- Stop CPU measurement before checking or converting Metal feedback. Reject absent timestamps and record `gpu_ns` in nanoseconds
- Use `Benchmark.error` for an invalid result and typed throws for failed setup or execution
- Use `nx bench` for comparisons and reports. Native threshold files form a separate baseline store
