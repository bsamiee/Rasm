# [SWIFT_BENCHMARKS]

Guide to package-benchmark suites of Swift libraries under `tests/benchmarks/swift/`.

## [01]-[PACKAGES]

`ordo-one/package-benchmark` is the one measurement package, as it alone pairs per-iteration samples with allocation, ARC, instruction, and system counters and exports every sample:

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
- Iterations follow `warmupIterations` (default 1) until `maxDuration` (1 s) or `maxIterations` (10,000), one sample each
- `scalingFactor` sets `benchmark.scaledIterations`, and every metric reports per scaled block
- `blackHole(_:)` and `identity(_:)` are `@_optimize(none)`, the first consuming a result and the second hiding an input from hoisting
- `startMeasurement()` and `stopMeasurement()` move the measured window inside the body, `measurement(_:_:)` records a `.custom` metric
- Metrics outside time take `.automatic` units: export divides a mean of 10,000 or more by 1,000 and rounds (14,600 exports as `15 (K)`)
- `--time-units` reaches `wallClock` and the CPU times alone, and `.custom` metrics count as countable, so they never export as nanoseconds
- `--run-count` reruns the tool into the same export file names, so each round needs its own `--path`
- Errors thrown from a body, `setup:`, or `Benchmark.setup` drop that benchmark from the export, and `run` still exits 0
- Benchmark processes exiting non-zero or crashing make the tool exit 3 and `swift package` fail

`XCTMetric` stays out of Rasm:
- Suites use Swift Testing alone, and the test plan's strict interop mode refuses XCTest, where `XCTMetric` runs inside `XCTestCase.measure` alone
- `measure` defaults to 5 iterations, whose exact Mann-Whitney test reaches gate.md's `alpha / m` for at most 6 metrics
- Baselines live in `.xcbaselines` per hardware record inside the project, a second store beside `tests/benchmarks/baselines/`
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
- Targets name their library plus `Benchmarks` (`EncodingBenchmarks`), mirroring `<Library>Tests`, never a theme
- Library names carry the category axis of `libs/swift/<category>/<Library>`, so no category folder repeats `Benchmarks/` beneath it
- One package resolves and builds the Rasm closure once per build
- `@rasm/nx-swift` derives host `metal` per target from a linked `Metal` or `MetalFX` or a direct shader-target dependency
- `BenchmarkSupport` is its own package, as SwiftPM refuses target paths outside a package root and the root never depends on package-benchmark
- Generators importing no benchmark framework stay in `TestSupport`
- Manifests restate root `swiftSettings`, as no manifest imports another

Manifest rows deciding builds:

```swift
let package = Package(
    name: "swift-benchmarks",
    traits: [.trait(name: "AllocationCounting", description: "Links the malloc interposer for allocation metrics")],
    dependencies: [
        .package(name: "Rasm", path: "../../.."), .package(path: "../../support/swift/BenchmarkSupport"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "<version>", traits: [.trait(name: "MallocInterposer", condition: .when(traits: ["AllocationCounting"]))])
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

Internal cores (reducers, state machines) stay unreachable from a separate package, as `package` access ends at the package boundary. Each takes `@_spi(Benchmarks) public` on the type and its event and effect types, and the target imports `@_spi(Benchmarks) internal import <Library>`, as a plain `internal import` under `InternalImportsByDefault` hides SPI declarations.

## [03]-[WORKLOADS]

Benchmarks measure one library member over inputs the product meets, at sizes that show its growth:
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
- Failures trap through `trapping(_:)`, as a thrown error only drops the benchmark from an export that still succeeds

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

Instrumentation changes cost, so each mode runs alone: `timed` under `paired`, `counters` and `counted` under default and `update`, and `smoke` once without warmup at scaling `.one`. The `AllocationCounting` trait builds `counted` alone.

Package-benchmark metrics map to `docs/benchmarks/gate.md` names, each in one mode:

| [INDEX] | [NATIVE]                                            | [CANONICAL]                                             | [CLASS] | [MODE]     |
| :-----: | :-------------------------------------------------- | :------------------------------------------------------ | :------ | :--------- |
|  [01]   | `wallClock`, `cpuTotal`                             | `wall_ns`, `cpu_ns`                                     | Timing  | `timed`    |
|  [02]   | `BenchmarkMetric.gpuNs`, raw name `gpu_ns`          | `gpu_ns`                                                | Timing  | `timed`    |
|  [03]   | `instructions`                                      | `instructions`                                          | Sampled | `counters` |
|  [04]   | `syscalls`, `contextSwitches`                       | `syscalls`, `context_switches`                          | Sampled | `counters` |
|  [05]   | `readBytesPhysical`, `writeBytesPhysical`           | `read_bytes`, `written_bytes`                           | Sampled | `counters` |
|  [06]   | `mallocCountTotal`, `mallocBytesCount`              | `alloc_count`, `alloc_bytes`                            | Exact   | `counted`  |
|  [07]   | `memoryLeakedBytes`                                 | `live_bytes`                                            | Exact   | `counted`  |
|  [08]   | `retainCount`, `releaseCount`, `retainReleaseDelta` | `retain_count`, `release_count`, `retain_release_delta` | Exact   | `counted`  |
|  [09]   | `peakMemoryResident`                                | `resident_peak_bytes`                                   | Sampled | `counted`  |

Mode facts from package-benchmark and malloc-interposer:
- Interposer prefixes a 16-byte header to every `malloc`, `calloc`, and `realloc` while linked, counting or not, moving small blocks up one size class
- ARC metrics swap the runtime's retain, release, and object-allocation pointers for counting adapters and disable its fast path while measuring
- `instructions` read `ri_instructions` through `proc_pid_rusage`, process-wide, with the clock and counter read cost subtracted
- `instructions` in one mode with `wallClock` put one `proc_pid_rusage` call inside each wall-clock sample, so they run apart
- XNU accumulates instructions and cycles only on hardware outside a hypervisor, and package-benchmark drops deltas of 0
- `peakMemoryResident` is a running maximum a Dispatch thread samples through `proc_pidinfo` every 10 ms, which adds threads and syscalls
- Malloc, free, and ARC counts sum every thread, so a benchmark with background work (Dispatch, a server task) marks them sampled
- `objectAllocCount` counts allocations `mallocCountTotal` already holds, so the decoder drops it
- Darwin lacks `readSyscalls`, `readBytesLogical`, and `writeBytesLogical`, and `writeSyscalls` holds `ri_logical_writes` bytes

Cache misses, branch mispredictions, and cycles stay with Instruments: package-benchmark reads no per-process counter beyond `ri_instructions`, and the CPU Counters template records them per run. Use `docs/benchmarks/metal.md` for GPU timing, warm state, capture boundaries, and GPU cases.

Attribution of a regression runs the benchmark executable directly, which package-benchmark treats as a debug run of every benchmark matching `--filter`:
- `BENCHMARK_MODE=timed xctrace record --template 'Time Profiler' --launch -- <bin>/<Library>Benchmarks --filter '<regex>'` profiles one family
- `--template 'Allocations'` shows allocation lifetimes the counted mode only counts
- `--template 'Metal System Trace'` shows encoder and GPU timelines of a `metal` target
- Points of Interest show each benchmark interval from its signposts, and `xctrace export --xpath` over table `os-signpost-interval` reads them as XML

## [05]-[INTEGRATION]

Use `docs/benchmarks/gate.md` for metric classes, statistics, thresholds, baseline keys, the ledger, and hosts.

`@rasm/nx-swift` infers one project per benchmark target, named for the target, with target `bench`, executor `@rasm/nx-swift:bench`, `cache: false`, and no parallelism. Tag `bench:host` and `metadata.host` `metal` mark Metal-bound targets, the rest `bench:headless`, and the package project keeps `build`, `check`, `upgrade`, and `clean`:

| [INDEX] | [CONFIGURATION] | [RUNS]                                                         | [RECORDS]                      |
| :-----: | :-------------- | :------------------------------------------------------------- | :----------------------------- |
|  [01]   | Default         | `counters` and `counted` rounds into one suite                 | Count comparison, ledger rows  |
|  [02]   | `update`        | Same runs, recorded as the count baseline after ratchet checks | Baseline                       |
|  [03]   | `paired`        | `timed` rounds of base and head targets, alternating           | Timing comparison, ledger rows |
|  [04]   | `smoke`         | `BENCHMARK_MODE=smoke`, each benchmark once                    | Nothing                        |
|  [05]   | `stacks`        | Counted build with `--allocation-stacks`                       | Nothing                        |

Each run invokes `swift package --disable-sandbox --scratch-path <scratch> --force-resolved-versions benchmark` with these arguments:
- `--target <Target> --format histogramSamples --path <dir>/<mode>[-<round>] --time-units nanoseconds --no-progress --quiet`
- `BENCHMARK_MODE=<mode>` in the environment, which each benchmark process inherits
- `--traits AllocationCounting` and a second scratch path for `counted` and `stacks`, as one scratch path holds one trait set
- `--target` is a whole-match regular expression, so a target name selects exactly one target

Raw samples reach the gate through one path:
- Exports land as `<baseline>.<target>.<name>.<metric>.histogram.samples.tsv`, a header `<description> <unit>` and one line per recorded value
- Configuration `units` of `.count` for every metric keeps counts and bytes unscaled, as the unit label multiplies back a rounded value alone
- Decoding maps native to canonical names and merges every mode's files into one `Suite` (`ecosystem: swift`, `suite: <Target>`), rounds in `rounds`
- Custom metrics ending in `_ns` decode as nanoseconds, as their export header carries label `#`
- `apple-toolchain` identity (Xcode and SDK build) and the package-benchmark version from `Package.resolved` name the toolchain

Rounds and pairs:
- Default runs take r rounds per mode with `2 / C(2r, r) < alpha / m` of gate.md [03], m counted from the target's benchmarks and sampled metrics
- `paired` runs take `n ≥ max(6, ⌊log₂(2m / alpha)⌋ + 1)` pairs of gate.md [03] for m timed series

Configuration `paired` follows gate.md [02]:
1. Executor writes `git archive <base>` into `.artifacts/bench/paired/<sha>/` and builds the base target there with the head's toolchain
2. Base and head `swift package benchmark --target <Target>` processes alternate in ABBA order under `BENCHMARK_MODE=timed`, each one round
3. Sample counts per round follow `maxDuration`, and each side keeps the same `scalingFactor`, so pairs share one batch size
4. Executor refuses a pair whose sides list different benchmarks or tags

Runners per configuration:

| [INDEX] | [RUNNER]                      | [CONFIGURATIONS]                                        |
| :-----: | :---------------------------- | :------------------------------------------------------ |
|  [01]   | Hosted `xcode-27`             | `smoke` of affected `bench:headless` targets            |
|  [02]   | Owner's Mac (`macbook-hosts`) | Default counts, `update`, `paired`, and `metal` targets |

## [06]-[PATTERNS]

`BenchmarkSupport` owns modes, refusals, and failure, so a target states cases alone and every target measures alike:

```swift
public enum MeasurementMode: String, Sendable {
    case timed, counters, counted, smoke

    public func configuration(tags: [String: String], scaling: BenchmarkScalingFactor = .one, timing extra: [BenchmarkMetric] = []) -> Benchmark.Configuration {
        let metrics: [BenchmarkMetric] =
            switch self {
            case .timed: [.wallClock, .cpuTotal] + extra
            case .counters: [.instructions, .syscalls, .contextSwitches, .readBytesPhysical, .writeBytesPhysical]
            case .counted: [.mallocCountTotal, .mallocBytesCount, .memoryLeakedBytes, .peakMemoryResident] + .arc
            case .smoke: [.wallClock]
            }
        let units = Dictionary(uniqueKeysWithValues: metrics.map { metric in (metric, BenchmarkUnits.count) })
        return switch self {
        case .smoke: .init(metrics: metrics, tags: tags, warmupIterations: 0, maxIterations: 1)
        default: .init(metrics: metrics, tags: tags, units: units, scalingFactor: scaling)
        }
    }
}
```

- `MeasurementMode.current` reads `BENCHMARK_MODE`, and `install()` sets `Benchmark.setup` to refuse a mode its build cannot measure
- `BenchmarkMetric.default` lists `mallocBytesCount` only when package-benchmark compiled with the interposer, so the mode check needs no compile flag
- Timed runs also refuse a thermal state above `.nominal` or Low Power Mode
- Refusals exit the benchmark process with `EX_TEMPFAIL`, the one failure path package-benchmark turns into a failed `swift package` run
- `trapping(_:)` turns a thrown error into `fatalError`, in sync and async overloads for bodies and setups
- `units` maps each metric, custom time metrics included, to `.count`, so exports hold raw values in place of values rounded to 1,000
- `smoke` drops `scaling`, so a scaled body runs one pass
- `BenchmarkMetric.gpuNs` is `.custom("gpu_ns")`, and `measureGPU(from:to:)` records `(to - from) * 1e9` rounded from commit feedback seconds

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

Anti-patterns and their fix:

| [INDEX] | [ANTI_PATTERN]                                        | [FIX]                                                  |
| :-----: | :---------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | One size, one input                                   | Sizes over 2 orders of magnitude, regimes as tags      |
|  [02]   | Nanosecond call as one iteration                      | `scaling: .kilo`, a new input per pass                 |
|  [03]   | Input captured from a module constant                 | Input from `setup:`                                    |
|  [04]   | Same input each scaled pass                           | `inputs[index % inputs.count]` or `identity(_:)`       |
|  [05]   | `metrics: .default` with timing and counts together   | `MeasurementMode` runs, one build each                 |
|  [06]   | `throughput` beside `wallClock`                       | `wallClock` alone                                      |
|  [07]   | Count metrics at `.automatic` units                   | `units` mapping every metric to `.count`               |
|  [08]   | Body or setup throwing into `benchmark.error`         | `trapping(_:)`, so the run fails                       |
|  [09]   | Synthetic corpus of `"<Prefix> <Noun> <n>"` titles    | Recorded titles with real length, case, and diacritics |
|  [10]   | Target named by theme                                 | Target per measured library                            |
|  [11]   | Benchmark of the benchmark's own helper code          | Library member called directly                         |
|  [12]   | Mutating setup value reused across iterations         | Fresh copy before `startMeasurement()`                 |
|  [13]   | Trivial call measured alone                           | Member inside the path that calls it                   |
|  [14]   | Package-benchmark `thresholds` or `baseline` commands | `nx bench` and its gate                                |
|  [15]   | `Benchmark.defaultConfiguration` listing metrics      | `MeasurementMode.configuration` per registration       |
