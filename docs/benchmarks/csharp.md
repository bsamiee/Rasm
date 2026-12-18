# [CSHARP_BENCHMARKS]

Guide to BenchmarkDotNet benchmarks of .NET libraries and hosted Rhino and Metal sessions under `tests/benchmarks/dotnet/`.

## [01]-[PACKAGES]

Each row does a job no other row does:

| [INDEX] | [PACKAGE]                                        | [ROLE]                                                                           |
| :-----: | :----------------------------------------------- | :------------------------------------------------------------------------------- |
|  [01]   | `BenchmarkDotNet`, `BenchmarkDotNet.Annotations` | Jobs, JIT stage, in-process diagnosers, Full JSON export, analyzers, weaver      |
|  [02]   | `Rasm.Benchmarking`                              | Profiles, validators, counter and footprint diagnosers, seeded fixtures, oracles |
|  [03]   | `RhinoHost` sources                              | Rhino.Inside boot, UI-thread effects, display harness, Grasshopper 2 plug-in     |
|  [04]   | `dotnet-trace`, `dotnet-counters`                | EventPipe traces and runtime counters of a hosted session                        |

BenchmarkDotNet tracks its nightly feed built from `master`, as SemVer orders `nightly` below `preview` and an updater picking the highest version moves backward; the pin moves by hand.

BenchmarkDotNet behavior the harness builds on:
- `IInProcessDiagnoser` runs its handler inside the benchmark process, and the engine awaits it on the benchmark thread at each `BenchmarkSignal`
- `EngineEventSource` writes `WorkloadActualStart` and `WorkloadActualStop` around each actual iteration once a listener enables it
- Iteration events fire after the engine's forced GC and outside the iteration clock, so a listener reads per-iteration counters without timing them
- JIT stage watches tier-up through `JitListener`, an `EventListener` on runtime events, and falls back to fixed delays when EventSource is off
- App TFMs for macOS default to the out-of-process `CsProj` toolchain, which builds nothing launchable for an app
- `InProcessValidator` refuses `[Arguments]` and `[ArgumentsSource]` and never checks environment variables, which an in-process job ignores
- Generated-project builds end at `IConfig.BuildTimeout`, 2 minutes by default, so the harness sets no limit and a queued build waits its turn
- Benchmarks return a public type, so an internal result leaves as `object` and a private typed member serves setup and cleanup

Rejected packages and features:
- `BenchmarkDotNet.Diagnostics.Windows` (`HardwareCounters`, `EtwProfiler`) -> ETW needs Windows and administrator rights
- `dotnet-counters` for hardware counters -> reads `System.Runtime` meters and EventCounters alone, no PMU counter
- `dotnet-trace collect-linux --perf-events` -> Linux perf events with administrator rights, and Rasm measures on macOS
- `PerfCollectProfiler` -> Linux `perfcollect` traces, and Rasm measures on macOS
- `BenchmarkDotNet.TestAdapter` and the Microsoft Testing Platform adapter -> a pass or fail result holds no sample
- `BenchmarkDotNet.Diagnostics.dotTrace`, `BenchmarkDotNet.Diagnostics.dotMemory` -> `EventPipeProfiler` and `dotnet-trace` read the same runtime
- NativeAOT toolchain -> Rhino loads plug-ins under tiered JIT, and benchmarks measure the code path products run
- `--statisticalTest`, `[Benchmark(Baseline = true)]` ratios, committed result folders -> the gate compares across commits
- R plot, HTML, and Markdown exporters -> no reader

## [02]-[LAYOUT]

Benchmark projects mirror `tests/libs/dotnet/`, one project per library assembly, the .NET unit of `docs/benchmarks/gate.md` layout:

```text
tests/benchmarks/dotnet/
  Directory.Build.props                                  BenchmarkDotNet, Rasm.Benchmarking, generated-project settings
  <category>/<Assembly>/<Assembly>.Benchmarks.csproj     Exe; BenchHost on hosted projects
  <category>/<Assembly>/Program.cs                       BenchmarkEntry.RunAsync with the assembly's host
  <category>/<Assembly>/<Folder>/<Type>Benchmarks.cs     one class per library type, folder as in libs/dotnet
  <category>/<Assembly>/<Folder>/<Folder>Fixtures.cs     inputs the folder's classes share
  rhino/Directory.Build.props                            imports RhinoHost.props for every hosted Rhino project
tests/support/dotnet/Rasm.Benchmarking/                  profiles, diagnosers, seeded fixtures, digest validators
tests/support/dotnet/RhinoHost/                          Rhino boot, display harness, Grasshopper 2 plug-in
tests/support/dotnet/MacOSHost/                          macOS app settings on Apple silicon, unhosted library elsewhere
```

Layout rules:
- `BenchHost` decides toolchain, ecosystem, and runner label, so hosted projects stay separate from headless work
- Folders and namespaces repeat the library's domain folders (`Files/`, `Color/`, `Intersections/`)
- Classes cover one library type, and `And` in a class name marks a split
- Benchmark assemblies receive the library's internals through the same friend grant as `$(AssemblyName).Tests`, for internal stages
- `Rasm.Benchmarking` stays free of host SDKs, so Metal and Rhino helpers sit with their host
- Suites declaring `[LoggerMessage]` reference `Microsoft.Extensions.Telemetry.Abstractions` directly when a library brings it
- Its build targets turn off the logging generator transitively, and its own generator reaches direct references alone

Metal projects import `MacOSHost.props` for the shared app and unhosted settings, and keep only their own:
- On Apple silicon the project builds a `net11.0-macos` app: the workload sets the platform and `MacOSDeploymentTarget` the minimum runtime
- `EnableDiagnostics` is true, as an optimized macOS app otherwise turns `EventSourceSupport` off and loses `JitListener` and iteration events
- Elsewhere the project builds an unhosted library with no sources, so graph and restore still evaluate it
- Each project keeps its own settings, such as `AllowUnsafeBlocks` for its fixtures and `MetricsSupport` for the library's meter

Benchmark ids are BenchmarkDotNet full names, `<Namespace>.<Class>.<Method>(<Param>: <value>)`, and ledger rows and baselines key each series by one:
- Benchmark ids stay fixed across implementation changes. A different measured operation or input regime takes a new id
- Renamed ids drop their baseline, and the gate refuses the run with `missing baseline coverage`
- Parameter values print through `ToString()`: case records return a kebab id (`zip-f16-4aov-1920x1080`), enums their member

Code names follow `docs/Naming.md`, and these members take one spelling across projects:

| [INDEX] | [MEMBER]   | [NAME]                                             | [HOLDS]                                             |
| :-----: | :--------- | :------------------------------------------------- | :-------------------------------------------------- |
|  [01]   | Class      | `<Type>Benchmarks`                                 | Benchmarks of one library type                      |
|  [02]   | Benchmark  | Library member's operation (`Decode`, `Union`)     | One public operation, returning its result          |
|  [03]   | Size axis  | `[Params]` named for its unit (`Texels`, `Solids`) | Sizes, smallest first                               |
|  [04]   | Regime     | Enum `<Type>Regime` or `[ParamsSource]` record     | Input distributions that change the code path       |
|  [05]   | Case       | `<Type>Case` record with `ToString()` id           | Size, regime, and settings of one case              |
|  [06]   | Setup      | `[GlobalSetup] Prepare`                            | Inputs of the selected case, then its oracle        |
|  [07]   | Cleanup    | `[GlobalCleanup] Verify`                           | Oracle repeated after measurement, then release     |
|  [08]   | Categories | `[BenchmarkCategory]`                              | Domain folder and host needs (`Interface`, `macOS`) |

## [03]-[WORKLOADS]

Benchmarks measure one public Rasm operation over inputs the product meets, at sizes showing its growth:
- Vendor calls stay only as the comparison case of a Rasm operation wrapping them
- Inputs come from the domain: architectural scenes, multi-AOV EXR renders, LUT lattices, Perso-Arabic and bidi text, façade grids
- `DeterministicLcg` seeds every generator, so each run reads identical bytes and a digest pins them
- Size axes cross the cache hierarchy: one size fitting the core's L2 cache, one past the system level cache
- Regimes name the input property that changes the code path: sorted and shuffled order, compression scheme, coplanar geometry
- `Prepare` builds the selected case alone, as static fields holding every case's inputs build all of them in each process
- Benchmarks return the operation's result, and lazy results (`Iterable`, LINQ) return `Strict()` or a fold
- Per-element operations run over a batch with `OperationsPerInvoke` at the batch size, so reports hold time per element
- `[IterationSetup]` serves only operations past 100 ms, as it forces one invocation per iteration
- Cheaper mutating work resets reused state inside the benchmark (`SetLength(0)` on a `RecyclableMemoryStream`)
- In-process suites take `[Params]` and `[ParamsSource]`, as `InProcessValidator` refuses `[Arguments]`
- Validate the result against a known answer or a domain invariant before timing. Use a digest to check repeatability after timing
- Ratios between cases are tests in `tests/libs/dotnet`, as setup runs once per case

Jobs shape each round:
- Measured jobs force tier 1 in the JIT stage, skip warmup, and run 15 to 20 iterations of 250 ms, as dotnet/performance `RecommendedConfig` does
- Each round starts a fresh benchmark process or hosted session. BenchmarkDotNet attaches the no-overhead diagnosers to the final launch within a run
- Measured jobs keep `LaunchCount` 1 so diagnoser samples cover every actual iteration in the round
- Heap, dynamic PGO profiles, pipeline caches, and native pools carry across in-process cases, so a case's result depends on the cases before it
- Round values read every `Actual` `Workload` iteration as nanoseconds per operation, outliers included
- `TooManyTestCasesValidator` caps one benchmark at 16 cases per job

Noise sources and their controls:
- Efficiency cores: `QosDiagnoser` sets `QOS_CLASS_USER_INTERACTIVE` at `BeforeEngine`, and `p_core_ratio` records placement
- Sleep and display sleep: `WakeLock` does nothing on macOS, so the executor runs the process under `caffeinate -dims`
- Spotlight, Time Machine, and backups compete for cores and storage on a shared machine
- Rhino `Interface` runs need a visible window and an awake display, as WindowServer paces Metal drawables
- Tiering and dynamic PGO change code during a run, so `JitTieringMode.Force` reaches tier 1 before the actual stage
- Code and data alignment move with unrelated edits, and `--memoryRandomization` exposes an alignment-sensitive case in diagnosis
- Exporters, thread-pool work, and solver threads run beside the benchmark, and `ThreadingDiagnoser` reports their work

## [04]-[MEASUREMENTS]

Series the decoder writes for each benchmark, with their `docs/benchmarks/gate.md` class:

| [INDEX] | [SERIES]                                 | [SOURCE]                                  | [UNIT]  | [CLASS] |
| :-----: | :--------------------------------------- | :---------------------------------------- | :------ | :------ |
|  [01]   | `wall_ns`                                | `Actual` `Workload` measurements          | `ns`    | Timing  |
|  [02]   | `alloc_bytes`                            | Full JSON `Memory`                        | `bytes` | Sampled |
|  [03]   | `gen0_collections` to `gen2_collections` | Full JSON `Memory`, per operation         | Count   | Sampled |
|  [04]   | `work_items`, `lock_contentions`         | `ThreadingDiagnoser`                      | Count   | Sampled |
|  [05]   | `exceptions`                             | `ExceptionDiagnoser`                      | Count   | Exact   |
|  [06]   | `instructions`                           | `CpuCounterDiagnoser`, per iteration      | Count   | Sampled |
|  [07]   | `cycles`                                 | `CpuCounterDiagnoser`, per iteration      | Count   | Timing  |
|  [08]   | `footprint_bytes`                        | `NativeMemoryDiagnoser`, per actual stage | `bytes` | Sampled |
|  [09]   | `footprint_growth_bytes`                 | `NativeMemoryDiagnoser`, per actual stage | `bytes` | Sampled |
|  [10]   | `gpu_ns`                                 | `MetalGpuDiagnoser`, per iteration        | `ns`    | Timing  |

Class rules:
- BenchmarkDotNet reports rounded bytes per operation from process-wide managed allocations
- `cycles` and every `_ns` series gate under `paired` alone, and stored baselines hold the count series

CPU counters:
- `thread_selfcounts(THSC_CPI_PER_PERF_LEVEL)` returns instructions and cycles of the calling thread per CPU perf level (`hw.nperflevels`)
- `CpuCounterHandler` reads it on the benchmark thread at `WorkloadActualStart` and `WorkloadActualStop`, so samples match the `wall_ns` count
- Deltas divide by the iteration's operations, and `p_core_ratio` is perf level 0 cycles over all cycles, recorded in `host` and never a series
- Single-threaded samples below gate.md's P-core floor refuse the run, and cases with work on other threads record the ratio without the floor
- `instructions` reads the benchmark thread in single-threaded cases, as process counts include JIT and GC threads
- Cases with work on other threads (parallel solves, Metal completion) read `instructions` from `proc_pid_rusage(RUSAGE_INFO_V6)` totals
- `rusage_info_v6` offsets: `ri_instructions` 248, `ri_cycles` 256, `ri_pinstructions` 320, `ri_pcycles` 328
- `thread_selfcounts` is an XNU SPI (`resource_private.h`) exported by `libsystem_kernel`, and Linux hosts record no counters

Native footprint:
- `footprint_growth_bytes` is the `ri_phys_footprint` change across the actual stage after blocking full GCs, less committed heap growth
- `ri_lifetime_max_phys_footprint` never falls within a process, so in-process suites read the peak of every earlier case
- `footprint_bytes` reads `ri_interval_max_phys_footprint` (offset 280) after `proc_reset_footprint_interval(pid)` at `BeforeActualRun`
- `proc_reset_footprint_interval` is a `libsystem_kernel` export from `libproc_private.h`, and XNU accepts it for a process of the same user
- Linux hosts write `5` to `/proc/self/clear_refs` at `BeforeActualRun` and read `VmHWM` from `/proc/self/status`
- Category `StableFootprint` turns a positive footprint delta into a failed case

Metal GPU time follows `docs/benchmarks/metal.md`, which owns `gpu_ns` and warm state:
- `MetalGpuDiagnoser` groups command buffer durations by actual iteration from the same `EngineEventSource` window
- Wall time holds CPU encoding, GPU execution, and the completion wait, and wall minus `gpu_ns` leaves host time
- Missing or failed command buffers fail the case

Measurement rules:
- `DisassemblyDiagnoser` output and EventPipe traces are evidence for diagnosis, never `Suite` metrics
- Codec writes go to a reused `RecyclableMemoryStream`, and disk reads measure a warm page cache

Hosted sessions take runtime evidence from outside the process:

```bash
dotnet-counters collect --process-id <pid> --counters System.Runtime --format json --output <dir>/counters.json
dotnet-trace collect --process-id <pid> --profile dotnet-sampled-thread-time --output <dir>/session.nettrace
dotnet-trace report <dir>/session.nettrace topN
```

- `dotnet-trace collect` reads profiles `dotnet-common`, `dotnet-sampled-thread-time`, `gc-verbose`, `gc-collect`, and `database`
- Counters reach `dotnet-counters` through EventSource, so the Metal app needs `EnableDiagnostics`
- Rhino load, document open, and Grasshopper solver sessions read counters this way, as their cost spans many cases

## [05]-[INTEGRATION]

Use `docs/benchmarks/gate.md` for metric classes, statistics, thresholds, baseline keys, the ledger, and hosts.

`@rasm/nx-dotnet` infers target `bench` with executor `@rasm/nx-dotnet:bench` for every `Exe` referencing BenchmarkDotNet, and profiles compose the host's toolchain:

| [INDEX] | [CONFIGURATION]         | [PROFILE]                                      | [HOSTS]           | [GATES] |
| :-----: | :---------------------- | :--------------------------------------------- | :---------------- | :------ |
|  [01]   | Default                 | `default` with the host's toolchain            | All               | Counts  |
|  [02]   | `update`                | Default profile, writes the count baseline     | All               | Nothing |
|  [03]   | `paired`                | `default` in fresh base and head processes     | All               | Timing  |
|  [04]   | `smoke`                 | `Job.Dry`, same-thread in-process              | All               | Nothing |
|  [05]   | `proxy`                 | 1 warmup, 5 iterations, memory, host toolchain | All               | Nothing |
|  [06]   | `analysis`              | Short run, memory, disassembly at depth 3      | Headless, `metal` | Nothing |
|  [07]   | `simd`                  | Baseline, AdvSIMD or AVX2 off, intrinsics off  | Headless          | Nothing |
|  [08]   | `trace`                 | `EventPipeProfiler` CPU sampling, extra run    | All               | Nothing |
|  [09]   | `headless`, `interface` | Rhino `Configurations` with `Optimize`         | `rhino`           | Counts  |

Profile rules:
- `proxy` and `trace` use the same-thread toolchain on both hosted runtimes, and `analysis` uses it on Metal
- `simd` sets `DOTNET_Enable*` variables, which only a launched process reads, so hosted projects hold no `simd` configuration
- Diagnostic profiles refuse `-c update`, and a partial run filters under one (`nx bench <project> -c proxy -- --filter <glob>`)
- Default and SIMD profiles request interactive QoS on macOS. Smoke and profiling omit the QoS diagnoser

Run sequence:
1. Executor builds the project in its optimized configuration
2. Executor runs `dotnet run --no-build` with `NxBenchArguments`, `BENCH_PROFILE`, and Full JSON export. macOS uses `caffeinate`
3. Decoder refuses a report with an attached debugger or a configuration other than `RELEASE`
4. Each benchmark becomes one suite entry named by its full name, holding every series of [04]-[MEASUREMENTS]
5. Executor passes the suite to the gate, which compares count series with the stored baseline

Raw samples and their canonical names:
- Full JSON `Measurements` rows with `IterationMode` `Workload` and `IterationStage` `Actual` -> `wall_ns`, grouped by `LaunchIndex` into rounds
- Full JSON `Memory.BytesAllocatedPerOperation` -> `alloc_bytes`
- Full JSON `Memory.Gen0Collections` to `Gen2Collections` ÷ `Memory.TotalOperations` -> `gen0_collections` to `gen2_collections`
- `ThreadingDiagnoser` `CompletedWorkItemCount`, `LockContentionCount` -> `work_items`, `lock_contentions`
- `ExceptionDiagnoser` `ExceptionFrequency` -> `exceptions`
- Decoder joins `<title>-samples-<diagnoser>.json` to Full JSON by case name and checks the actual iteration count
- `Metrics` ids `Allocated Memory` and `Gen0Collects` to `Gen2Collects` (per 1,000 operations) repeat Full JSON `Memory`, so the decoder drops them
- `HostEnvironmentInfo` supplies runtime, BenchmarkDotNet, SDK, and CPU identity. Counter files supply the lowest observed `p_core_ratio`

Rounds:
- First complete round supplies the observed metric family for sizing the remaining rounds through the shared gate
- Hosted suites start one host session per round. Stored baselines contain count metrics and keep timing in run artifacts

Configuration `paired` follows gate.md [02]:
1. Executor builds the merge-base archive through `BenchGate.base`. Native dependency builds run in the archived Nx workspace
2. Base and head alternate `dotnet run` processes in ABBA order, each with `LaunchCount` 1 and each process one round
3. Gate derives the pair count from the observed timing metrics and compares per-operation round statistics

Runners per configuration:

| [INDEX] | [RUNNER]                      | [CONFIGURATIONS]                                                             |
| :-----: | :---------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | Hosted `ubuntu-26.04`         | `smoke` of affected headless projects                                        |
|  [02]   | Hosted `xcode-27`             | `smoke` of macOS-only headless projects                                      |
|  [03]   | Owner's Mac (`macbook-hosts`) | `paired`, default for CPU counters and footprint, `metal` and `rhino` suites |

## [06]-[PATTERNS]

Case records hold the id for each workload. In this pattern, `LutFixtures.DecodeInput` returns encoded data with a digest of its known lattice:

```csharp
// --- [MODELS] --------------------------------------------------------------------------

public sealed record LutCase(string Name, LutFormat Format, int Edge) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Files")]
public class LutFormatBenchmarks {
    private byte[] _source = [];
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public LutCase Case { get; init; } = Cases().First();

    public static IEnumerable<LutCase> Cases() => [new("cube-17", LutFormat.Cube, 17), new("cube-65", LutFormat.Cube, 65), new("clf-33", LutFormat.Clf, 33)];

    [GlobalSetup]
    public void Prepare() {
        (_source, _expected) = LutFixtures.DecodeInput(Case.Format, Case.Edge);
        DigestValidator.RequireEqual(Case.Name, _expected, LutFixtures.Digest(Decode()));
    }

    [Benchmark]
    public ColorTransform Decode() => Case.Format.Decode(_source).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Case.Name, _expected, LutFixtures.Digest(Decode()));
}
```

Host toolchains compose into each profile. `Program` passes `BenchHost` to `BenchmarkEntry`:

```csharp
private static Job Hosted(Job job, BenchHost host) =>
    host switch {
        BenchHost.Headless => job,
        BenchHost.Metal or BenchHost.Rhino => job.WithToolchain(SameThreadInProcess),
    };
```

Counter handlers enable `EngineEventSource` at `BeforeActualRun`, disable it at `AfterActualRun`, and read the benchmark thread at each iteration's start and stop. `PerfLevelCounters.Read` stands for the `thread_selfcounts` call, and `PerfCounts` for its per-level record with subtraction:

```csharp
protected override void OnEventWritten(EventWrittenEventArgs written) =>
    (_start, _samples) = (written.EventId, written.Payload) switch {
        (EngineEventSource.WorkloadActualStartEventId, [long operations]) => ((PerfLevelCounters.Read(), operations), _samples),
        (EngineEventSource.WorkloadActualStopEventId, _) => (_start, _samples.Add((PerfLevelCounters.Read() - _start.Counts, _start.Operations))),
        _ => (_start, _samples),
    };
```

Anti-patterns and their fixes:

| [INDEX] | [WRONG_FORM]                                                   | [CORRECT_FORM]                                          |
| :-----: | :------------------------------------------------------------- | :------------------------------------------------------ |
|  [01]   | One size, one input                                            | Size axis and regime axis over domain inputs            |
|  [02]   | Size folded into a regime enum member                          | Separate `[Params]` size and regime axes                |
|  [03]   | Ternary choosing a prebuilt static input inside the benchmark  | `Prepare` builds the selected case into fields          |
|  [04]   | `[Arguments]` in an in-process suite                           | `[Params]` or `[ParamsSource]`                          |
|  [05]   | Vendor call measured alone                                     | Rasm operation, vendor call as its comparison case      |
|  [06]   | Hand loop over per-element calls with no `OperationsPerInvoke` | Batch operation, or `OperationsPerInvoke` at batch size |
|  [07]   | Cross-case ratio oracle in `[GlobalSetup]`                     | Test in `tests/libs/dotnet`, case digest in setup       |
|  [08]   | Class over many library types                                  | One `<Type>Benchmarks` class per library type           |
|  [09]   | `ri_lifetime_max_phys_footprint` as a per-case peak            | Interval peak after `proc_reset_footprint_interval`     |
|  [10]   | Counters across the whole actual stage                         | Per-iteration window from `EngineEventSource`           |
|  [11]   | Mean per case as a BenchmarkDotNet `Metric`                    | Per-iteration samples through the diagnoser's exporter  |
|  [12]   | Out-of-process diagnostic profile on a macOS app               | Host toolchain composed into the profile                |
|  [13]   | `[IterationSetup]` around an operation under 100 ms            | Reset reused state inside the benchmark                 |
|  [14]   | New workload or input regime under an existing id              | New id, old series retired                              |
