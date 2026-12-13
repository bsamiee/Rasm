# [SWIFT_BENCHMARKS]

Benchmark specification for Swift libraries under `tests/benchmarks/swift/`: tools, layout, workload rules, measurements, Nx and ledger integration, and the benchmarks each library owes.

## [01]-[PACKAGES]

`ordo-one/package-benchmark` 1.43.2 (2026-12-08, newest tag) is the one measurement package, as it alone pairs per-iteration samples with allocation, ARC, instruction, and system counters and exports every sample:

| [INDEX] | [PACKAGE]                           | [ROLE]                      | [DECISION]                                                        |
| :-----: | :---------------------------------- | :-------------------------- | :---------------------------------------------------------------- |
|  [01]   | `ordo-one/package-benchmark`        | Every gated benchmark       | Used through `benchmark` with `--format histogramSamples` alone   |
|  [02]   | `ordo-one/malloc-interposer`        | Malloc counts and stacks    | Used through trait `MallocInterposer`, in the counted build alone |
|  [03]   | Instruments, `xctrace`              | Attribution of a regression | Used by hand, never a gate                                        |
|  [04]   | `apple/swift-collections-benchmark` | Size-sweep charts           | Rejected, time alone, no allocation or instruction counters       |
|  [05]   | `XCTMetric`, `measure(metrics:)`    | App launch, hitches         | Rejected, see below                                               |
|  [06]   | Hand-written timers                 | Ad hoc harness              | Rejected, as `swift-protobuf`'s `Date`, mean, and stddev show     |

Package-benchmark facts the design reads:
- `Benchmark(_:configuration:closure:setup:teardown:)` takes sync, async, throwing, and `@isolated(any)` bodies, looping on their isolation
- `setup:` runs once before warmup and hands its value to the body, which keeps input construction out of every sample
- `BenchmarkTool` spawns one process per benchmark per run, and `Benchmark.setup` runs inside it before that benchmark
- Iterations follow `warmupIterations` (default 1) until `maxDuration` (1 s) or `maxIterations` (10,000), one sample each
- `scalingFactor` sets `benchmark.scaledIterations`, and every metric reports per scaled block
- `blackHole(_:)` and `identity(_:)` are `@_optimize(none)`, the first consuming a result and the second hiding an input from hoisting
- `startMeasurement()` and `stopMeasurement()` move the measured window inside the body, `measurement(_:_:)` records a `.custom` metric
- Samples go into an HDR histogram of 3 significant digits, and the export writes each recorded value, sorted ascending
- Metrics outside time take `.automatic` units: export divides a mean of 10,000 or more by 1,000 and rounds (14,600 exports as `15 (K)`)
- `--time-units` reaches `wallClock` and the CPU times alone, and `.custom` metrics count as countable, so they never export as nanoseconds
- `--metric` replaces each benchmark's metrics for one run, and `--filter` matches the name without its tags
- `--run-count` reruns the tool into the same export file names, so each round needs its own `--path`
- Errors thrown from a body, `setup:`, or `Benchmark.setup` drop that benchmark from the export, and `run` still exits 0
- Benchmark processes exiting non-zero or crashing make the tool exit 3 and `swift package` fail
- `OSSignposter` intervals mark each benchmark, its warmup, and each explicit start under subsystem `one.ordo.benchmark`, category `.pointsOfInterest`
- `--allocation-stacks` records each allocation's stack through the Swift `Runtime` module on macOS 26 and later, measuring malloc metrics alone
- Its `baseline` and `thresholds` commands, `Thresholds/` folders, and `BenchmarkThresholds` stay unused, as the ledger holds the one baseline

`XCTMetric` stays out of Rasm:
- Suites use Swift Testing alone, and the test plan's strict interop mode refuses XCTest, where `XCTMetric` runs inside `XCTestCase.measure` alone
- `measure` defaults to 5 iterations, and an exact 5-against-5 Mann-Whitney test reaches `p < 0.01` only at total separation
- Baselines live in `.xcbaselines` per hardware record inside the project, a second store beside the ledger
- No metric counts mallocs, frees, or retains, which decide most Rasm regressions

## [02]-[LAYOUT]

One package holds every Swift benchmark, and each measured library owns one executable target:

```text
tests/benchmarks/swift/
  Package.swift                    swift-benchmarks, trait AllocationCounting, one executable target per measured library
  Package.resolved
  Benchmarks/<Library>Benchmarks/
    <Library>Benchmarks.swift      let benchmarks: installs the mode and calls one registration per subject
    <Subject>Benchmarks.swift      func <subject>Benchmarks(_:), every case of one library type
    Corpus/                        recorded inputs, declared as target resources
tests/support/swift/
  BenchmarkSupport/                package BenchmarkSupport: MeasurementMode, trapping(_:), custom metrics
  TestSupport/                     framework-free fixtures, a root product suites link too
```

Layout rules:
- Targets sit directly in `Benchmarks/`, as the command plugin keeps executable targets whose parent folder carries that exact name
- Targets name their library plus `Benchmarks` (`EncodingBenchmarks`), mirroring `<Library>Tests`, never a theme (`DataBenchmarks`)
- Library names carry the category axis of `libs/swift/<category>/<Library>`, so no category folder repeats `Benchmarks/` beneath it
- One package resolves and builds the Rasm closure once per build, where a package per host built it twice
- `@rasm/nx-swift` derives host `metal` per target from a linked `Metal` or `MetalFX` or a direct shader-target dependency
- `BenchmarkSupport` is its own package, as SwiftPM refuses target paths outside a package root and the root never depends on package-benchmark
- Generators importing no benchmark framework stay in `TestSupport` (`Date.testEpoch`, `Locale.testPOSIX`, `KeyboardLayoutFixture`, `OffscreenCanvas`)
- Manifests stay at `swift-tools-version: 6.4` under the 6.5 snapshot compiler, and restate root `swiftSettings`, as no manifest imports another

Manifest rows deciding builds:

```swift
// swift-tools-version: 6.4
let package = Package(
    name: "swift-benchmarks", platforms: [.macOS(.v27)],
    traits: [.trait(name: "AllocationCounting", description: "Links the malloc interposer for allocation metrics")],
    dependencies: [
        .package(name: "Rasm", path: "../../.."), .package(path: "../../support/swift/BenchmarkSupport"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.43.2", traits: [.trait(name: "MallocInterposer", condition: .when(traits: ["AllocationCounting"]))])
    ],
    targets: suites.map { suite, dependencies in .executableTarget(name: suite, dependencies: dependencies, path: "Benchmarks/\(suite)", plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]) })
```

- `traits:` on the benchmark dependency omits `.defaults`, as `MallocInterposer` is a default trait and the timed build must not link it
- `BenchmarkSupport` declares its benchmark dependency with `traits: []`, as SwiftPM unions the traits every dependent enables
- `swift package --traits AllocationCounting benchmark` selects the counted build, since SwiftPM passes global trait options into plugin builds
- `suites` maps each target to `Benchmark`, `BenchmarkSupport`, and Rasm products, and a target with `Corpus/` adds `resources: [.copy("Corpus")]`

Names follow `docs/Naming.md` Swift forms, and these members take one spelling across targets:

| [INDEX] | [MEMBER]       | [NAME]                                       | [HOLDS]                                                        |
| :-----: | :------------- | :------------------------------------------- | :------------------------------------------------------------- |
|  [01]   | Benchmark name | `"<Type>.<member>"`                          | Library member measured (`"SearchMatcher.ranked"`)             |
|  [02]   | Parameter      | `tags: ["<axis>": "<value>"]`                | Size and regime, appended by the package as `(axis: value)`    |
|  [03]   | Registration   | `func <subject>Benchmarks(_ mode:)`          | Every case of one library type, in `<Subject>Benchmarks.swift` |
|  [04]   | Size axis      | `static let sizes: [Int]`                    | Sizes of one operation, smallest first, on the corpus type     |
|  [05]   | Regime axis    | `enum <Subject>Regime: String, CaseIterable` | Input distributions, raw value as tag value                    |
|  [06]   | Corpus         | `enum <Subject>Corpus`                       | Deterministic generators and resource readers of one subject   |
|  [07]   | Custom metric  | `BenchmarkMetric.<name>`                     | Static on `BenchmarkMetric` in `BenchmarkSupport` (`.gpuNs`)   |

Benchmark and tag spellings reach the ledger through export file names, where package-benchmark replaces `/` and space with `_`:
- Tag keys are lowerCamelCase axis names (`candidates`, `chunkBytes`), and values are tokens without space or `/` (`window-sol`, `3840x2160`)
- Names repeat across tags alone, as a second registration of one name and tag set traps at registration

## [03]-[WORKLOADS]

Benchmarks measure one library member over inputs the product meets, at sizes that show its growth:
- Inputs come from what Rasm processes: recorded RPC frames, application and command titles, `uchr` layouts, real window sets, screen captures
- Synthetic generators reproduce a recorded distribution (frame mix, title length, diacritics) from a fixed seed
- Sizes span 2 orders of magnitude or more, so a quadratic step shows as a 100-fold gap between rows and a fixed cost as a flat column
- Regimes name the input class that changes the code path (`miss`, `prefix`, `diacritic`, `discontiguous`), each a tag, never one blended input
- Size and regime axes multiply through `product(_:_:)` from Algorithms, so a new axis value joins every case
- Each family includes the worst case a user reaches (100,000 search candidates, 64 tiled windows, 4K surfaces), not only the common one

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
- Failures trap through `trapping(_:)`, as a thrown error only drops the benchmark from an export that still succeeds

Samples decide a result only in sufficient number and on a quiet machine:
- Iterations land between 10 µs and 10 ms through `scalingFactor`, above clock and `proc_pid_rusage` overhead
- Timed rounds are separate tool runs, and each starts every benchmark in a new process, so rounds hold layout and address-space variance
- Warmup covers page faults, lazy statics, caches, and pipeline compilation, and a case needing more than 1 iteration states `warmupIterations`
- Exported samples arrive sorted by value, so drift across a run shows only in an Instruments trace

macOS noise sources and their handling on Apple silicon:
- Efficiency cores: macOS places threads by QoS and load, so a busy machine moves benchmark threads there, and the runner holds no other load
- Thermal pressure and Low Power Mode: timed runs exit before measuring when `thermalState` exceeds `.nominal` or `isLowPowerModeEnabled`
- Spotlight, Time Machine, `mds`, and Xcode indexing raise context switches, which the timed mode records beside wall time
- GitHub-hosted macOS runners are virtual machines, where wall time varies with the host and `ri_instructions` reads 0
- Linux plays no part: every Swift package declares `.macOS(.v27)` and links AppKit, Metal, or Darwin

## [04]-[MEASUREMENTS]

Instrumentation changes cost, so each mode runs alone, and the `AllocationCounting` trait selects the counted build:

| [INDEX] | [MODE]         | [BUILD]              | [METRICS]                                                                                 |
| :-----: | :------------- | :------------------- | :---------------------------------------------------------------------------------------- |
|  [01]   | `timed`        | No interposer        | `wallClock`, `cpuTotal`, `syscalls`, `contextSwitches`, custom time metrics               |
|  [02]   | `instructions` | No interposer        | `instructions`                                                                            |
|  [03]   | `counted`      | `AllocationCounting` | `mallocCountTotal`, `mallocBytesCount`, `memoryLeakedBytes`, `peakMemoryResident`, `.arc` |
|  [04]   | `smoke`        | No interposer        | `wallClock`, one iteration, no warmup, scaling `.one`                                     |

Mode facts read from package-benchmark and malloc-interposer source:
- Interposer prefixes a 16-byte header to every `malloc`, `calloc`, and `realloc` while linked, counting or not, moving small blocks up one size class
- ARC metrics swap the runtime's retain, release, and object-allocation pointers for counting adapters and disable its fast path while measuring
- `instructions` read `ri_instructions` through `proc_pid_rusage`, process-wide, with the clock and counter read cost subtracted
- `instructions` in one mode with `wallClock` put one `proc_pid_rusage` call inside each wall-clock sample, so they run apart
- XNU accumulates instructions and cycles only on hardware outside a hypervisor, and package-benchmark drops deltas of 0
- `peakMemoryResident` is a running maximum a Dispatch thread samples through `proc_pidinfo` every 10 ms, which adds threads and syscalls
- Malloc and free counts sum every thread's counters, so a benchmark with background work (Dispatch, a server task) counts that work too
- `throughput` is `1e9 / wallClock` per sample, so no mode lists it
- Darwin lacks `readSyscalls`, `readBytesLogical`, and `writeBytesLogical`, and `writeSyscalls` holds `ri_logical_writes` bytes

Measurements beyond time, by question:

| [INDEX] | [QUESTION]                       | [METRIC]                                          | [BUDGET]                            |
| :-----: | :------------------------------- | :------------------------------------------------ | :---------------------------------- |
|  [01]   | More work per call               | `instructions`                                    | `instructions`                      |
|  [02]   | More heap traffic                | `mallocCountTotal`, `mallocBytesCount`            | `ceiling`                           |
|  [03]   | Memory kept past the call        | `memoryLeakedBytes`, `retainReleaseDelta`         | `ceiling`, `zero-tolerance` at zero |
|  [04]   | Reference counting in a hot loop | `retainCount`, `releaseCount`, `objectAllocCount` | `ceiling`                           |
|  [05]   | Working set                      | `peakMemoryResident`                              | `ceiling`                           |
|  [06]   | Kernel round trips               | `syscalls`, `contextSwitches`                     | `latency`                           |
|  [07]   | GPU execution                    | `gpu_ns` from `gpuStartTime`, `gpuEndTime`        | `latency`                           |
|  [08]   | Bytes read or written            | `readBytesPhysical`, `writeBytesPhysical`         | `ceiling`                           |

Cache misses, branch mispredictions, and cycles stay with Instruments: package-benchmark reads no per-process counter beyond `ri_instructions`, and the CPU Counters template records them per run. Use `docs/benchmarks/metal.md` for GPU timing, warm state, capture boundaries, and the GPU cases of `RenderingBenchmarks` and `EffectsBenchmarks`.

Attribution of a regression runs the benchmark executable directly, which package-benchmark treats as a debug run of every benchmark matching `--filter`:
- `BENCHMARK_MODE=timed xctrace record --template 'Time Profiler' --launch -- <bin>/<Library>Benchmarks --filter '<regex>'` profiles one family
- `--template 'Allocations'` shows allocation lifetimes the counted mode only counts
- `--template 'Metal System Trace'` shows encoder and GPU timelines of a `metal` target
- Points of Interest show each benchmark interval from its signposts, and `xctrace export --xpath` over table `os-signpost-interval` reads them as XML
- `nx bench <target> -c stacks` prints allocation sites per benchmark from the counted build

## [05]-[INTEGRATION]

`@rasm/nx-swift` infers one project per benchmark target, named for the target, with target `bench`, executor `@rasm/nx-swift:bench`, `cache: false`, and no parallelism. Tag `bench:host` and `metadata.host` `metal` mark Metal-bound targets, the rest `bench:headless`, and the package project keeps `build`, `check`, `upgrade`, and `clean`:

| [INDEX] | [CONFIGURATION] | [RUNS]                                                        | [RECORDS]                     |
| :-----: | :-------------- | :------------------------------------------------------------ | :---------------------------- |
|  [01]   | Default         | `instructions`, `counted`, then `timed` rounds into one suite | Gated comparison, ledger rows |
|  [02]   | `update`        | Same runs, recorded as the baseline after ratchet checks      | Baseline                      |
|  [03]   | `smoke`         | `BENCHMARK_MODE=smoke`, each benchmark once                   | Nothing                       |
|  [04]   | `stacks`        | Counted build with `--allocation-stacks`                      | Nothing                       |

Each run invokes `swift package --disable-sandbox --scratch-path <scratch> --force-resolved-versions benchmark` with these arguments:
- `--target <Target> --format histogramSamples --path <dir>/<mode>[-<round>] --time-units nanoseconds --no-progress --quiet`
- `BENCHMARK_MODE=<mode>` in the environment, which each benchmark process inherits
- `--traits AllocationCounting` and a second scratch path for `counted` and `stacks`, as one scratch path holds one trait set
- `--target` is a whole-match regular expression, so a target name selects exactly one target

Raw samples reach the ledger through one path:
- Exports land as `<baseline>.<target>.<name>.<metric>.histogram.samples.tsv`, a header `<description> <unit>` and one line per recorded value
- Configuration `units` of `.count` for every metric keeps counts and bytes unscaled, as the unit label multiplies back a rounded value alone
- Decoding merges every mode's files by target and name into one `Suite` (`ecosystem: swift`, `suite: <Target>`), timed rounds in `rounds`
- Budgets: memory and malloc bytes `ceiling` in `bytes`, malloc, free, and ARC counts `ceiling`, `instructions` `instructions`, others `latency`
- `ceiling` metrics with an all-zero baseline become `zero-tolerance`, so an allocation-free path stays allocation-free
- Custom metrics ending in `_ns` decode as nanoseconds, so `noiseFloorNs` applies to `gpu_ns` as to `wallClock`
- `BenchGate` compares with `tests/benchmarks/baselines/swift/<platform>-<arch>/<Target>.json` and appends one ledger row per metric
- Rows in `tests/benchmarks/ledger/decision.tsv` hold time, commit, suite, benchmark, metric, medians, `delta_pct`, `p_value`, and `decision`
- Benchmarks or metrics missing from a run against its baseline refuse the run, and benchmarks new to a run pass unrecorded until `-c update`

`Policy` decides each metric in this order, with the Swift executor's defaults (`alpha: 0.01`, `minDeltaRatio: 0.05`, `instructionMinDeltaRatio: 0.01`, `noiseFloorNs: 50`, `tailRatio: 0.1`, `allocTolerance: 0.01`):
1. `zero-tolerance` regresses on any rise of the maximum
2. `ceiling` regresses once the median rises past `allocTolerance` of the baseline median, `allocToleranceBytes` added for bytes
3. One-sample sides regress on a shift past `minDeltaRatio` and `noiseFloorNs`
4. Significant median shifts past both bounds regress, the p-value from a round bootstrap with rounds and Mann-Whitney U without
5. P90 regresses once it rises past `tailRatio` and the round bootstrap's lower confidence bound exceeds zero
6. Significant shifts the other way past both bounds record `keep`, every other comparison `unchanged`

Benjamini-Hochberg adjusts p-values once 10 or more timed metrics compare, so a metric duplicating another (`throughput` beside `wallClock`) adds one more test to the family and gates one change twice.

Executor changes the design requires, against `products/developer/nx/swift/executors/bench/executor.ts` at HEAD:

| [INDEX] | [CURRENT]                                                             | [REQUIRED]                                                 |
| :-----: | :-------------------------------------------------------------------- | :--------------------------------------------------------- |
|  [01]   | One run, `.default` metrics with interposer, ARC, and timing together | Modes in separate runs, counted with a second scratch path |
|  [02]   | Counts at `.automatic` units, divided by 1,000 and rounded            | `units` of `.count` from `BenchmarkSupport`                |
|  [03]   | Pooled samples, `rounds` never set                                    | Option `rounds` (default 5) of `timed` runs into `rounds`  |
|  [04]   | `smoke` runs every iteration, ungated                                 | `BENCHMARK_MODE=smoke`, one iteration per benchmark        |
|  [05]   | `gpuTime` decodes without a unit, outside `noiseFloorNs`              | `_ns` suffix decodes as nanoseconds                        |
|  [06]   | `throughput` gated beside `wallClock`, without `noiseFloorNs`         | No mode measures `throughput`                              |
|  [07]   | Failed benchmarks leave the export, and the run passes                | `trapping(_:)` and host refusals end the benchmark process |

CI and hosts:
- `ci.yml` runs `check`, `test`, and `build` and never `bench`, and the Swift macOS job builds and checks the package project
- `host-tests.yml` runs `build` and `check` over `bench:host` projects, which Swift target projects lack, so it compiles no Swift benchmark
- Hosted macOS jobs run `bench -c smoke` over affected `bench:headless` targets, a check of setup, oracles, and bodies without timing
- Owner's Apple-silicon runner (`host-tests.yml` label `metal`) runs gated `bench` for every target on `main`, the one machine whose samples gate
- Instruction and malloc counts change with the compiler, so a new `apple-toolchain` identity (Xcode and SDK build) takes `-c update`

## [06]-[PATTERNS]

`BenchmarkSupport` owns modes, refusals, and failure, so a target states cases alone and every target measures alike:

```swift
public import Benchmark
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeasurementMode: String, Sendable {
    case timed, instructions, counted, smoke

    public static let current = ProcessInfo.processInfo.environment["BENCHMARK_MODE"].flatMap(Self.init(rawValue:)) ?? .timed

    public func configuration(tags: [String: String], scaling: BenchmarkScalingFactor = .one, timing extra: [BenchmarkMetric] = []) -> Benchmark.Configuration {
        let metrics: [BenchmarkMetric] =
            switch self {
            case .timed: [.wallClock, .cpuTotal, .syscalls, .contextSwitches] + extra
            case .instructions: [.instructions]
            case .counted: [.mallocCountTotal, .mallocBytesCount, .memoryLeakedBytes, .peakMemoryResident] + .arc
            case .smoke: [.wallClock]
            }
        let units = Dictionary(uniqueKeysWithValues: metrics.map { metric in (metric, BenchmarkUnits.count) })
        return switch self {
        case .smoke: .init(metrics: metrics, tags: tags, warmupIterations: 0, maxIterations: 1)
        default: .init(metrics: metrics, tags: tags, units: units, scalingFactor: scaling)
        }
    }

    public func install() {
        Benchmark.setup = { [self] in
            switch refusal(.processInfo, interposed: BenchmarkMetric.default.contains(.mallocBytesCount)) {
            case let reason?: refuse(reason)
            case nil: ()
            }
        }
    }

    func refusal(_ process: ProcessInfo, interposed: Bool) -> String? {
        switch (self, interposed, process.thermalState, process.isLowPowerModeEnabled) {
        case (.counted, false, _, _): "counted mode needs --traits AllocationCounting"
        case (.timed, true, _, _), (.instructions, true, _, _): "\(rawValue) mode needs a build without AllocationCounting"
        case (.timed, _, let state, let lowPower) where state != .nominal || lowPower: "host busy: thermal state \(state.rawValue), low power \(lowPower)"
        default: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@inlinable public func trapping<Value, Failure: Error>(_ body: () throws(Failure) -> Value) -> Value {
    do { return try body() } catch { fatalError(String(reflecting: error)) }
}

func refuse(_ reason: String) -> Never {
    FileHandle.standardError.write(Data("refused: \(reason)\n".utf8))
    exit(EX_TEMPFAIL)
}

// --- [CONSTANTS] -----------------------------------------------------------------------

extension BenchmarkMetric { public static let gpuNs = Self.custom("gpu_ns") }
```

- `BenchmarkMetric.default` lists `mallocBytesCount` only when package-benchmark compiled with the interposer, so the mode check needs no compile flag
- `refuse` exits the benchmark process non-zero, the one failure path package-benchmark turns into a failed `swift package` run
- `units` maps each metric, custom time metrics included, to `.count`, so exports hold raw values in place of values rounded to 1,000
- `smoke` drops `scaling`, so a scaled body runs one pass
- `trapping(_:)` has an `async` overload of the same shape for async bodies and setups

Targets compose registrations, and each registration multiplies its axes:

```swift
let benchmarks: @Sendable () -> Void = {
    MeasurementMode.current.install()
    [searchMatcherBenchmarks].forEach { register in register(.current) }
}

func searchMatcherBenchmarks(_ mode: MeasurementMode) {
    product(SearchCorpus.sizes, SearchRegime.allCases).forEach { count, regime in
        Benchmark("SearchMatcher.ranked", configuration: mode.configuration(tags: ["candidates": "\(count)", "regime": regime.rawValue])) { _, fixture in
            blackHole(fixture.matcher.ranked(fixture.candidates, limit: 25, candidate: Optional.some))
        } setup: {
            SearchCorpus.fixture(count, regime: regime, locale: .testPOSIX)
        }
    }
}
```

`SearchCorpus.fixture` builds the matcher and recorded titles and checks the oracle, and `SearchCorpus`, `SearchRegime`, and `ColorCorpus` stand for each target's corpus and regime types.

Calls below 10 µs repeat inside one sample and read a new input each pass:

```swift
func perceptualColorBenchmarks(_ mode: MeasurementMode) {
    ColorDifferenceMethod.allCases.forEach { method in
        Benchmark("PerceptualColor.deltaE", configuration: mode.configuration(tags: ["method": method.rawValue], scaling: .kilo)) { benchmark, pairs in
            benchmark.scaledIterations.forEach { index in
                let (color, partner) = pairs[index % pairs.count]
                blackHole(color.deltaE(to: partner, method: method))
            }
        } setup: {
            ColorCorpus.pairs(1_024)
        }
    }
}
```

Work that consumes its state builds that state per iteration, before the window opens:

```swift
Benchmark("Broadcast.yield", configuration: mode.configuration(tags: ["subscribers": "\(subscribers)"])) { benchmark, payloads in
    let broadcast = Broadcast<UInt64>()
    let streams = (0..<subscribers).map { _ in broadcast.stream() }
    benchmark.startMeasurement()
    blackHole(
        await withTaskGroup { group in
            streams.forEach { stream in group.addTask { await stream.reduce(0) { received, _ in received + 1 } } }
            payloads.forEach(broadcast.yield)
            broadcast.finish()
            return await group.reduce(0, +)
        })
} setup: {
    ConcurrencyCorpus.payloads(1_024)
}
```

`mode` and `subscribers` come from the enclosing registration.

Internal cores (`DesktopState.reduce`, `TapRouterState.step`, `MultitouchStateMachine.process`) stay unreachable from a separate package, as `package` access ends at the package boundary. Each takes `@_spi(Benchmarks) public` on the reducer type and its event and effect types, and the target imports `@_spi(Benchmarks) internal import WindowControl`, a spelling Swift 6.4 accepts under `InternalImportsByDefault`, where a plain `internal import` hides SPI declarations. Vapor's benchmarks use the same form for `makeBenchmarkResponder()`.

Anti-patterns and their fix:

| [INDEX] | [ANTI_PATTERN]                                                       | [FIX]                                                             |
| :-----: | :------------------------------------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | One size, one input (`Hex.encode` at 256 bytes)                      | Sizes over 2 orders of magnitude, regimes as tags                 |
|  [02]   | Nanosecond call as one iteration (`RubberBand.offset`)               | `scaling: .kilo`, a new input per pass                            |
|  [03]   | Input captured from a module constant (`probes`, `frameTimes`)       | Input from `setup:`                                               |
|  [04]   | Same input each scaled pass                                          | `inputs[index % inputs.count]` or `identity(_:)`                  |
|  [05]   | `metrics: .default` with timing and counts together                  | `MeasurementMode` runs, one build each                            |
|  [06]   | `throughput` beside `wallClock`                                      | `wallClock` alone                                                 |
|  [07]   | Count metrics at `.automatic` units                                  | `units` mapping every metric to `.count`                          |
|  [08]   | Body or setup throwing into `benchmark.error`                        | `trapping(_:)`, so the run fails                                  |
|  [09]   | Synthetic corpus of `"<Prefix> <Noun> <n>"` titles                   | Recorded titles with real length, case, and diacritics            |
|  [10]   | Target named by theme (`DataBenchmarks`)                             | Target per measured library (`EncodingBenchmarks`)                |
|  [11]   | Benchmark of the benchmark's own code (`traversed`, `lines` helpers) | Library member called directly                                    |
|  [12]   | Mutating setup value reused across iterations                        | Fresh copy before `startMeasurement()`                            |
|  [13]   | Trivial call measured alone (`RPCError.reason` per error)            | Member inside the path that calls it (`RPCConnection` round trip) |
|  [14]   | Package-benchmark `thresholds` or `baseline` commands                | `nx bench`, ledger                                                |

## [07]-[TARGETS]

Each row is one benchmark family of a library member, run in every mode, its axes listing tag values. Rules for the rebuild, from reading the current packages against their libraries:
- `headless` and `metal` merge into one package, and themed targets (`DataBenchmarks`, `WindowLayoutBenchmarks`, `MetalBenchmarks`) split by library
- Wrappers around the measured call (`lines`, `decoded`, `traversed`, `solved`) go, and bodies call the library member through `trapping(_:)`
- Families under 10 µs per call (`RubberBand.offset`, `QuarticMomentum.sample`, `PerceptualColor.*`) take `scaling` and per-pass inputs
- Module constants captured by bodies (`probes`, `frameTimes`, `targets`, `displayBounds`) move into `setup:`
- `Benchmark.defaultConfiguration = .init(metrics: .default + ...)` lines go, as `MeasurementMode.configuration` owns metrics

`EncodingBenchmarks` (`serialization/Encoding`), over recorded RPC frames in `Corpus/`:

| [INDEX] | [SYMBOL]                    | [AXES]                                                   | [WHY]                                     |
| :-----: | :-------------------------- | :------------------------------------------------------- | :---------------------------------------- |
|  [01]   | `JSONLines.encode`          | 64 / 4,096 / 65,536 records, tagged enum or `JSONValue`  | Every RPC and CLI line written            |
|  [02]   | `JSONLines.decode`          | 64 / 4,096 / 65,536 records, tagged enum or `JSONValue`  | Every line read, macro-generated decoding |
|  [03]   | `JSONLines.chunks`          | 64 B / 4 KiB / 64 KiB chunks, whole or split frames      | Framing cost, allocations per frame       |
|  [04]   | `JSONValue` decode, encode  | 16 / 256 / 4,096 entries, flat or 8 levels deep          | Untyped automation results                |
|  [05]   | `Hex.encode`, `Hex.decode`  | 256 B / 64 KiB / 1 MiB, each case                        | Digests and binary fields                 |
|  [06]   | `EncodedError.init`, encode | Depth 1 / 4 / 32, `.hoist` or `.nest`                    | Reply of every failed call                |
|  [07]   | `AggregateError.traverse`   | 64 / 2,048 / 65,536 items, no, sparse, or dense failures | Validation over whole inputs              |

`SearchBenchmarks` (`text/Search`), over installed application and command titles recorded into `Corpus/`, regimes `prefix`, `subsequence`, `multiword`, `diacritic`, and `miss`:

| [INDEX] | [SYMBOL]                      | [AXES]                                           | [WHY]                          |
| :-----: | :---------------------------- | :----------------------------------------------- | :----------------------------- |
|  [01]   | `SearchMatcher.ranked`        | 1,000 / 10,000 / 100,000 titles, each regime     | Launcher latency per keystroke |
|  [02]   | `SearchMatcher.rankedMatches` | 1,000 / 10,000 / 100,000 titles, each regime     | Highlight ranges of shown rows |
|  [03]   | `SearchMatcher.emphasis`      | 25 shown rows, each regime                       | Per-row work after ranking     |
|  [04]   | `SearchMatcher.init`          | 1 / 8 / 64 characters, ASCII or composed Unicode | Query folding per keystroke    |

`ColorBenchmarks` (`graphics/Color`), headless, `scaling: .kilo` over 1,024 recorded colors:

| [INDEX] | [SYMBOL]                                     | [AXES]                                   | [WHY]                            |
| :-----: | :------------------------------------------- | :--------------------------------------- | :------------------------------- |
|  [01]   | `PerceptualColor.gamutMapped`, `.encoded`    | `ColorGamut.allCases`                    | Every themed color drawn         |
|  [02]   | `PerceptualColor.mixed`, `.deltaE`           | `MixColorSpace`, `ColorDifferenceMethod` | Solver inner loops               |
|  [03]   | `PerceptualColor.contrast`                   | `ContrastAlgorithm.allCases`             | Solver inner loops               |
|  [04]   | `ViewingConditions.correlates`, `.color`     | `CAMModel.allCases`                      | Appearance model round trips     |
|  [05]   | `ColorDeficiency.simulate`, `.daltonize`     | Each cone, monochromacy                  | Accessibility previews           |
|  [06]   | `SolvedColorScheme.solve`                    | Variant, contrast, gamut                 | Theme solve at launch and change |
|  [07]   | `ColorScale.solve`                           | 2 / 4 / 16 backdrops                     | Scale per accent                 |
|  [08]   | `ColorGradient.sampledColors`, `.cgGradient` | 2 / 8 / 64 stops, `maximumDeltaE`        | Gradient tessellation per draw   |

`RenderingBenchmarks` (`graphics/Rendering`), host `metal`, CPU cases beside the GPU cases `docs/benchmarks/metal.md` lists:

| [INDEX] | [SYMBOL]                                 | [AXES]                                                   | [WHY]                            |
| :-----: | :--------------------------------------- | :------------------------------------------------------- | :------------------------------- |
|  [01]   | `VectorGeometry.buildScene`              | 64 / 1,024 / 16,384 paths, 1080p and 4K                  | CPU tile binning per vector pass |
|  [02]   | `VectorGeometry.contentDigest`           | 1,024 / 65,536 / 1,048,576 points                        | Scene cache key per frame        |
|  [03]   | `VectorGeometry.splitQuadraticMonotonic` | 1,024 curves, monotonic or S-shaped, `.kilo`             | Curve preparation per path       |
|  [04]   | `RasterSnapshot.applying`, `.merging`    | 16 / 256 / 4,096 tiles, sparse or dense, also `.cropped` | Raster cache bookkeeping         |
|  [05]   | `ImageStreamExporter.export`             | 1080p / 4K / 5K, each pixel layout                       | Encode and write cost            |
|  [06]   | `CGImage.scaled(longestSide:)`           | 5K capture to 1,024 / 2,048 sides                        | Capture scaling per automation   |
|  [07]   | `CGImage.drew(after:_:)`                 | Same, one-region, or full-frame change, 1080p and 5K     | Change detection per action step |
|  [08]   | `CGImage.contrasts(in:)`                 | 1 / 32 / 256 text regions of a captured window           | Recognition contrast per capture |

`EffectsBenchmarks` (`ui/Effects`), host `metal`, holds the GPU cases `docs/benchmarks/metal.md` lists.

`InterfaceBenchmarks` (`ui/Interface`), headless, `@MainActor` bodies for main-actor types:

| [INDEX] | [SYMBOL]                                         | [AXES]                           | [WHY]                           |
| :-----: | :----------------------------------------------- | :------------------------------- | :------------------------------ |
|  [01]   | `OverlayReducer.reduce`                          | 16 / 256 / 4,096 overlays        | Event handling of every overlay |
|  [02]   | `SecondOrderDynamics.sample`                     | 240 frames, each preset, `.kilo` | Animation step per value        |
|  [03]   | `BallisticSpring.sample`                         | 240 frames, `.kilo`              | Animation step per value        |
|  [04]   | `SplitTree.inserting`, `.removing`, `.path(to:)` | 4 / 64 / 1,024 panes             | Workbench edits, focus moves    |
|  [05]   | `RubberBand.offset`, `QuarticMomentum.sample`    | 240 frames, `.kilo`              | Overscroll and fling per frame  |
|  [06]   | `PixelStepAccumulator.accumulate`                | 240 deltas, `.kilo`              | Scroll step per event           |
|  [07]   | `ResidualScrollCurve.residual`                   | 240 frames, `.kilo`              | Scroll step per event           |

`DesktopBenchmarks` (`macos/Desktop`), headless, over window sets recorded from real displays:

| [INDEX] | [SYMBOL]                                               | [AXES]                 | [WHY]                           |
| :-----: | :----------------------------------------------------- | :--------------------- | :------------------------------ |
|  [01]   | `TilingWorkspace.inserting`, `.balancing`, `.neighbor` | 8 / 64 / 256 leaves    | Tiling edit per window event    |
|  [02]   | `TilingNode.resolveFrames`, `.splitBoundaryHit`        | 8 / 64 / 256 leaves    | Layout, drag hit test per frame |
|  [03]   | `StripWorkspace.resolveLayout`                         | 4 / 32 / 256 columns   | Strip layout solve              |
|  [04]   | `AxisSolveRequest.spans`                               | 4 / 32 / 256 columns   | Strip layout solve              |
|  [05]   | `ZoneLayout.resolvedZoneRects`, `.selectZone`          | 4 / 32 / 128 zones     | Zone overlay per pointer move   |
|  [06]   | `WindowPlacement.resolve`                              | 8 / 64 / 512 obstacles | Placement on window creation    |
|  [07]   | `StashLedger.stashing`, `.updatingReveal`              | 4 / 64 / 512 windows   | Edge reveal per pointer move    |

`WindowControlBenchmarks` (`macos/WindowControl`), headless, through `@_spi(Benchmarks)`:

| [INDEX] | [SYMBOL]                         | [AXES]                                 | [WHY]                                   |
| :-----: | :------------------------------- | :------------------------------------- | :-------------------------------------- |
|  [01]   | `TapRouterState.step`            | 1,024 recorded events, each kind       | Slow tap callbacks get the tap disabled |
|  [02]   | `MultitouchStateMachine.process` | 1,024 recorded frames, 1 to 5 contacts | Trackpad frame per refresh              |
|  [03]   | `DesktopState.reduce`            | 256 / 4,096 recorded events            | Every desktop event, effect allocations |

`KeyboardBenchmarks` (`hid/Keyboard`), headless, over `KeyboardLayoutFixture` and installed `uchr` layouts:

| [INDEX] | [SYMBOL]                                  | [AXES]                                  | [WHY]                           |
| :-----: | :---------------------------------------- | :-------------------------------------- | :------------------------------ |
|  [01]   | `KeyboardLayout.init(data:keyboardType:)` | US, German, Japanese, Dvorak            | Parse per input source change   |
|  [02]   | `KeyboardLayout.translate`                | Every key code, modifier mask, dead key | Legend and shortcut display     |
|  [03]   | `KeyboardLayout.strokes(typing:)`         | ASCII, Latin-1, dead-key text, 4 KiB    | Automation typing per character |

`ConcurrencyBenchmarks` (`system/Concurrency`), `CachingBenchmarks` (`storage/Caching`), and `ProcessesBenchmarks` (`system/Processes`), headless:

| [INDEX] | [SYMBOL]                                   | [AXES]                                              | [WHY]                               |
| :-----: | :----------------------------------------- | :-------------------------------------------------- | :---------------------------------- |
|  [01]   | `Broadcast.yield`                          | 1 / 4 / 16 / 64 subscribers, 1,024 messages         | State fan-out, `contextSwitches`    |
|  [02]   | `TurnQueue.perform`                        | 1 / 64 keys, 16 / 256 tasks                         | Keyed serial turns under contention |
|  [03]   | `BoundedCache.insert`, `.touch`            | 64 / 4,096 entries, Zipf hit ratio 0.5 / 0.9 / 0.99 | Eviction cost of caches             |
|  [04]   | `ProcessInstance.init(of:)`, `.presence()` | 1 / 64 / 512 live processes                         | Automation polling, `syscalls`      |

`RPCBenchmarks` (`network/RPC`), headless, over `TestSupport.UnixSocket`, client and server in one process, so counts hold both:

| [INDEX] | [SYMBOL]                                    | [AXES]                                           | [WHY]                      |
| :-----: | :------------------------------------------ | :----------------------------------------------- | :------------------------- |
|  [01]   | `RPCConnection` over `RPCTransport.socket`  | 64 B / 4 KiB / 256 KiB replies, 1 / 16 in flight | Every Rasad and Relay call |
|  [02]   | `RPCConnection.stream`                      | 1,024 / 65,536 items, 1 / 64 per chunk           | Streamed results           |
|  [03]   | `RPCError.reason(classifying:)` with encode | 1,024 failures inside one reply path             | Failure replies            |

Automation queries over accessibility (`InterfaceQuery`, `ProcessAXWorker`) and `WindowServer` sessions need a login session, a live application, and an accessibility grant, so they wait for a session host the host-tests runner provides.

## [08]-[SOURCES]

Repository sources:
- `tests/benchmarks/swift/{headless,metal}/`, `tests/support/swift/TestSupport/*.swift`, `Package.swift`
- `products/developer/nx/swift/executors/bench/{executor.ts,schema.json}`, `products/developer/nx/swift/plugin.ts` (commit `0186e17552`)
- `libs/typescript/developer/nx/benchmark/{gate,policy,sample,suite,ratchet}.ts`, `libs/typescript/developer/nx/workspace.ts` `benchmarkPaths`
- `tests/benchmarks/ledger/decision.tsv`, `.github/workflows/{ci,host-tests}.yml`, `.github/ci.jq`, `.github/actions/apple-toolchain/action.yml`
- `docs/Swift.md`, `docs/functional/Swift.md`, `docs/Naming.md`, `docs/benchmarks/metal.md`, `libs/swift/**` symbols named in [07]

Package sources:
- [package-benchmark](https://github.com/ordo-one/package-benchmark) 1.43.2: `Sources/Benchmark/{Benchmark,BenchmarkExecutor,Statistics}.swift`
- Package-benchmark `Sources/Benchmark/{BenchmarkRunner,BenchmarkMetric+Defaults,BenchmarkResult,Blackhole}.swift`, `ARCStatsProducer.swift`
- Package-benchmark `OperatingSystemStats/OperatingSystemStatsProducer+Darwin.swift`, `Sources/SwiftRuntimeHooks/shims.c`
- Package-benchmark `Package.swift`, `Plugins/BenchmarkTool/BenchmarkTool{,+Export,+Operations}.swift`, `Plugins/BenchmarkCommandPlugin/*.swift`
- [malloc-interposer](https://github.com/ordo-one/malloc-interposer) 1.6.2: `Sources/MallocInterposerC/{include/interposer.h,src/interposer-darwin.c}`
- SwiftPM `Sources/CoreCommands/{Options,SwiftCommandState}.swift`, `Sources/Commands/Utilities/PluginDelegate.swift`
- XNU (`apple-oss-distributions/xnu`) `doc/observability/recount.md`, `osfmk/kern/recount.c`

Projects studied:
- [01]-[SWIFT_NIO](https://github.com/apple/swift-nio): `Benchmarks/Thresholds/<swift>/`, `scripts/check_benchmark_thresholds.sh`
- [02]-[VAPOR](https://github.com/vapor/vapor): `Benchmarks/README.md`, `Benchmarks/Package.swift`, trait `AllocationCounting`, `BENCHMARK_MODE`
- [03]-[SWIFT_FOUNDATION](https://github.com/swiftlang/swift-foundation): `Benchmarks/Benchmarks/JSON/`, its `canada.json` and `twitter.json` corpus
- [04]-[SWIFT_CERTIFICATES](https://github.com/apple/swift-certificates): `Benchmarks/Benchmarks/CertificatesBenchmark/`, Mozilla root corpus
- [05]-[SWIFT_COLLECTIONS](https://github.com/apple/swift-collections): `Benchmarks/Sources/Benchmarks/DequeBenchmarks.swift`, chart libraries
- [06]-[HUMMINGBIRD](https://github.com/hummingbird-project/hummingbird): `Benchmarks/HummingbirdBenchmarks/`, `.github/workflows/benchmark.yml`
- [07]-[SWIFT_SYNTAX](https://github.com/swiftlang/swift-syntax): `Tests/PerformanceTest/InstructionsCountAssertion.swift`
- [08]-[SWIFT_PROTOBUF](https://github.com/apple/swift-protobuf): `Performance/Harness.swift`, `Performance/perf_runner.sh`
