# [CSHARP_BENCHMARKS]

BenchmarkDotNet suites under `tests/benchmarks/dotnet/` measure .NET libraries headless, in a Metal app, and inside Rhino. Use `docs/benchmarks/gate.md` for configurations, baselines, and metric names.

## [01]-[PACKAGES]

`BenchmarkDotNet` pins a nightly build by hand as an exact range, since SemVer orders `nightly` below `preview` and an updater moves it backward. Rejected packages and features:

| [INDEX] | [PACKAGE]                                         | [REASON]                                   |
| :-----: | :------------------------------------------------ | :----------------------------------------- |
|  [01]   | `BenchmarkDotNet.Diagnostics.Windows`             | ETW needs Windows and administrator rights |
|  [02]   | `PerfCollectProfiler`, `dotnet-trace` perf events | Linux alone, suites measure on macOS       |
|  [03]   | `BenchmarkDotNet.TestAdapter`                     | Pass or fail result without samples        |
|  [04]   | `dotTrace` and `dotMemory` diagnosers             | `EventPipeProfiler` reads the same runtime |
|  [05]   | NativeAOT toolchain                               | Rhino loads plug-ins under tiered JIT      |
|  [06]   | `--statisticalTest`, `Baseline = true`            | Gate compares across commits               |

## [02]-[LAYOUT]

```text
tests/benchmarks/dotnet/
  Directory.Build.props                               # BenchmarkDotNet, Rasm.Benchmarking, generated-project settings
  <category>/<Assembly>/<Assembly>.Benchmarks.csproj  # one per library assembly, BenchHost on hosted ones
  <category>/<Assembly>/Program.cs                    # BenchmarkEntry.RunAsync with its BenchHost
  <category>/<Assembly>/<Folder>/<Type>Benchmarks.cs  # one class per library type, folder as in libs/dotnet
  rhino/Directory.Build.props                         # RhinoHost.props for every Rhino project
tests/support/dotnet/
  Rasm.Benchmarking/                                  # profiles, diagnosers, seeded generator, digest validator
  RhinoHost/                                          # Rhino startup, display harness, Grasshopper 2 plug-in
  MacOSHost/                                          # macOS app on Apple silicon, unhosted library elsewhere
```

- `Rasm.Benchmarking` references no host SDK, so Rhino helpers sit in `RhinoHost`
- Suites declaring `[LoggerMessage]` reference `Microsoft.Extensions.Telemetry.Abstractions` directly, as its targets turn off the logging generator
- Benchmark ids are full names, `<Namespace>.<Class>.<Method>(<Param>: <value>)`, and case records print a kebab id (`zip-f16-4aov-1920x1080`)

| [INDEX] | [MEMBER]  | [NAME]                                             |
| :-----: | :-------- | :------------------------------------------------- |
|  [01]   | Class     | `<Type>Benchmarks`                                 |
|  [02]   | Benchmark | Library member's operation (`Decode`, `Union`)     |
|  [03]   | Size      | `[Params]` named for its unit (`Texels`, `Solids`) |
|  [04]   | Regime    | Enum `<Type>Regime`, or a `<Type>Case` record      |
|  [05]   | Setup     | `[GlobalSetup] Prepare`, checking the first result |
|  [06]   | Cleanup   | `[GlobalCleanup] Verify`, repeating the check      |

## [03]-[CASES]

Harness validators refuse a benchmark without a category, more than 16 cases per job, and duplicate arguments. `DeterministicLcg` seeds inputs, and `DigestValidator.RequireEqual` compares result digests:
- Jobs force tier 1, run one launch of at most 20 iterations at 250 ms, and warm up on Metal alone
- Category `StableFootprint` fails a case that retains native memory
- Category `Interface` marks Rhino cases needing a visible window and an awake display
- `CpuCounterDiagnoser.ProcessCounters` counts the whole process for work on other threads, always in Rhino
- Cases counted on one thread refuse a run with under 98% of cycles on performance cores
- Metal cases state command buffers through `MetalGpuDiagnoser.ExpectCommandBuffers`, and a missing or failed buffer fails the case

## [04]-[RUNS]

`@rasm/nx-dotnet` infers `bench` for each `Exe` referencing BenchmarkDotNet, with the host as ecosystem. Metal and Rhino projects run every profile in process on one thread:

| [INDEX] | [CONFIGURATION]         | [RUNS]                                             | [HOSTS]         |
| :-----: | :---------------------- | :------------------------------------------------- | :-------------- |
|  [01]   | `proxy`                 | Short run with memory, taking `-- --filter <glob>` | All             |
|  [02]   | `analysis`              | Short run with memory and disassembly              | Headless, Metal |
|  [03]   | `simd`                  | Baseline, narrower vectors, and intrinsics off     | Headless        |
|  [04]   | `trace`                 | CPU sampling through `EventPipeProfiler`           | All             |
|  [05]   | `headless`, `interface` | Gated run of one Rhino `Configurations` row        | Rhino           |

Configurations `proxy`, `analysis`, `simd`, and `trace` are ungated. Runs on macOS hold the machine awake through `caffeinate`, and outputs go to `.artifacts/dotnet/bench/`:

| [INDEX] | [METRIC]                                                | [SOURCE]                                           |
| :-----: | :------------------------------------------------------ | :------------------------------------------------- |
|  [01]   | `alloc_bytes`, `gen0_collections` to `gen2_collections` | Memory diagnoser                                   |
|  [02]   | `alloc_count`                                           | EventPipe allocation samples, an estimate          |
|  [03]   | `work_items`, `lock_contentions`                        | Threading diagnoser                                |
|  [04]   | `exceptions`                                            | Exception diagnoser, with no growth tolerated      |
|  [05]   | `instructions`, `cycles`, `energy_nj`                   | `CpuCounterDiagnoser` per iteration, macOS alone   |
|  [06]   | `live_bytes`, `footprint_bytes`                         | `NativeMemoryDiagnoser` across the measured stage  |
|  [07]   | `footprint_growth_bytes`                                | Footprint change less managed heap growth          |
|  [08]   | `gpu_ns`, `schedule_ns`                                 | `MetalGpuDiagnoser`, GPU run and driver scheduling |

Hosted sessions too long for a case (Rhino load, document open) take `dotnet-counters` and `dotnet-trace` attached by process id.
