# [CSHARP_BENCHMARKS]

Benchmark projects under `tests/benchmarks/dotnet/`: packages, layout, workloads, measurements, Nx and ledger integration, patterns, and targets.

## [01]-[PACKAGES]

Each row does a job no other row does:

| [INDEX] | [PACKAGE]                                        | [ROLE]                                                                           |
| :-----: | :----------------------------------------------- | :------------------------------------------------------------------------------- |
|  [01]   | `BenchmarkDotNet`, `BenchmarkDotNet.Annotations` | Jobs, JIT stage, in-process diagnosers, Full JSON export, analyzers, weaver      |
|  [02]   | `Rasm.Benchmarking`                              | Profiles, validators, counter and footprint diagnosers, seeded fixtures, oracles |
|  [03]   | `RhinoHost` sources                              | Rhino.Inside boot, UI-thread effects, display harness, Grasshopper 2 plug-in     |
|  [04]   | `dotnet-trace`, `dotnet-counters`                | EventPipe traces and runtime counters of a hosted session                        |

BenchmarkDotNet pins its newest build, the nightly `0.16.0-nightly.<date>.<build>` from the project's MyGet feed, built from `master`:
- `NuGet.config` maps `BenchmarkDotNet*` to the MyGet source, and `Directory.Packages.props` names the nightly exactly
- SemVer orders `nightly` below `preview`, so an updater picking the highest version returns `0.16.0-preview.2` and the pin moves by hand
- Diagnoser API (`IInProcessDiagnoser`, `IInProcessDiagnoserHandler`, `BenchmarkSignal`) matches `0.16.0-preview.2`, and the 0.16 API tidy touched helpers alone
- Preview 2 sets `TC_OnStackReplacement=0` in processes it launches, and `master` reverts it, so headless and in-process jobs tier the same way
- `master` restores in-process priority only after raising it succeeded, where preview 2 lowered a process started above normal priority

BenchmarkDotNet behavior the harness builds on, read from source:
- `IInProcessDiagnoser` runs its handler inside the benchmark process, and the engine awaits it on the benchmark thread at each `BenchmarkSignal`
- `EngineEventSource` (`BenchmarkDotNet.EngineEventSource`) writes `WorkloadActualStart` and `WorkloadActualStop` around each actual iteration once a listener enables it
- Iteration events fire after the engine's forced GC and outside the iteration clock, so a listener reads per-iteration counters without timing them
- JIT stage watches tier-up through `JitListener`, an `EventListener` on runtime events, and falls back to fixed delays when EventSource is off
- `JitTieringMode.Force` drives the benchmark and its callees through every tier and skips the long-running bailout
- Launched processes get `TC_CallCountingDelayMs=0`, and in-process jobs keep the runtime's call-counting delay, which `JitListener` waits out
- `JsonExporter.Full` writes each `Measurement` with launch index, iteration mode, stage, index, operations, and nanoseconds, then each `Metric`
- `HostEnvironmentInfo` in Full JSON names runtime version, BenchmarkDotNet version, SDK version, processor, and core counts
- Android, iOS, and tvOS default to in-process toolchains, and macOS and Mac Catalyst app TFMs default to the out-of-process `CsProj` toolchain
- `CoreRuntime` reads `TargetPlatformAttribute`, so `net10.0-macos27.0` resolves a macOS platform runtime
- `InProcessValidator` refuses `[Arguments]` and `[ArgumentsSource]` and never checks environment variables, which an in-process job ignores
- `DisassemblyDiagnoser` disassembles Arm64 through Capstone inside the benchmark process, accepts `InProcessEmitToolchain`, and refuses `RunInHost` on macOS
- `EventPipeProfiler` attaches through `DiagnosticsClient` by process id, its own process under an in-process toolchain
- `WakeLock` holds a Windows power request alone, and does nothing on macOS or Linux
- `[IterationSetup]` sets invocation count and unroll factor to 1 unless the job states them

Rejected packages and features:
- `BenchmarkDotNet.Diagnostics.Windows` (`HardwareCounters`, `EtwProfiler`) -> ETW needs Windows and administrator rights, and pull request #3184 keeps counters on ETW
- `dotnet-counters` for hardware counters -> reads `System.Runtime` meters and EventCounters alone, no PMU counter
- `dotnet-trace collect-linux --perf-events` -> Linux perf events with administrator rights, a runtime of 10 or later, and no Rasm Linux bare metal
- `PerfCollectProfiler` -> Linux `perfcollect` traces, and Rasm measures on macOS
- `BenchmarkDotNet.TestAdapter` and the Microsoft Testing Platform adapter -> a pass or fail result holds no sample, and #3229 is unmerged
- `BenchmarkDotNet.Diagnostics.dotTrace`, `BenchmarkDotNet.Diagnostics.dotMemory` -> `EventPipeProfiler` and `dotnet-trace` read the same runtime
- NativeAOT toolchain -> no project sets `PublishAot`, and Rhino loads plug-ins under tiered JIT
- `--statisticalTest`, `[Benchmark(Baseline = true)]` ratios, committed result folders -> the ledger gate compares across commits
- R plot, HTML, and Markdown exporters -> no reader

## [02]-[LAYOUT]

Benchmark projects mirror `tests/libs/dotnet/`, one project per library assembly:

```text
tests/benchmarks/dotnet/
  Directory.Build.props                                  BenchmarkDotNet, Rasm.Benchmarking, generated-project settings
  <category>/<Assembly>/<Assembly>.Benchmarks.csproj     Exe; BenchHost on hosted projects
  <category>/<Assembly>/Program.cs                       BenchmarkEntry.RunAsync with the host's default profile
  <category>/<Assembly>/<Folder>/<Type>Benchmarks.cs     one class per library type, folder as in libs/dotnet
  <category>/<Assembly>/<Folder>/<Folder>Fixtures.cs     inputs the folder's classes share
  rhino/Directory.Build.props                            imports RhinoHost.props for every hosted Rhino project
tests/support/dotnet/Rasm.Benchmarking/
  BenchmarkConfigs.cs                                    BenchProfile, jobs per host, validators, BenchmarkEntry
  CpuCounterDiagnoser.cs, NativeMemoryDiagnoser.cs, MetalGpuDiagnoser.cs, QosDiagnoser.cs
  DeterministicLcg.cs, ProceduralFixtures.cs, DigestValidator.cs
tests/support/dotnet/RhinoHost/
  RhinoBenchHost.cs, DisplayBenchHarness.cs, Grasshopper2BenchPlugIn.cs   linked by RhinoHost.targets
```

| [INDEX] | [PROJECT]                                                  | [HOST]   | [REPLACES]                    |
| :-----: | :--------------------------------------------------------- | :------- | :---------------------------- |
|  [01]   | `geometry/Rasm.Geometry/Rasm.Geometry.Benchmarks`          | Headless | `Rasm.Libraries/Geometry`     |
|  [02]   | `drawing/Rasm.Drafting/Rasm.Drafting.Benchmarks`           | Headless | `Rasm.Libraries/Drafting`     |
|  [03]   | `graphics/Rasm.Imaging/Rasm.Imaging.Benchmarks`            | Headless | `Rasm.Libraries/Imaging`      |
|  [04]   | `ui/Rasm.UI/Rasm.UI.Benchmarks`                            | Headless | `Rasm.Libraries/UI`           |
|  [05]   | `runtime/Rasm.Telemetry/Rasm.Telemetry.Benchmarks`         | Headless | `Rasm.Libraries/Telemetry`    |
|  [06]   | `graphics/Rasm.Metal/Rasm.Metal.Benchmarks`                | `metal`  | `Rasm.Metal`                  |
|  [07]   | `rhino/Rasm.Rhino/Rasm.Rhino.Benchmarks`                   | `rhino`  | `Display`, `Document`, `Interop` |
|  [08]   | `rhino/Rasm.Rhino.Modeling/Rasm.Rhino.Modeling.Benchmarks` | `rhino`  | `Modeling`                    |
|  [09]   | `rhino/Rasm.Grasshopper/Rasm.Grasshopper.Benchmarks`       | `rhino`  | `Grasshopper`                 |

Projects follow library assemblies, not hosts:
- Gate refuses a baseline run with forwarded arguments, so a suite's baseline is one whole run, and a per-host aggregate reruns every library to record one
- Nx selects a benchmark project through its `ProjectReference` edges, and an aggregate runs five libraries for an edit to one
- `BenchHost` decides toolchain, default profile, and runner label, so a host never shares a project with headless work
- Folders and namespaces repeat the library's domain folders (`Files/`, `Color/`, `Intersections/`)
- Classes cover one library type, and `And` in a class name (`FourierAndSortingBenchmarks`) marks a split
- Root `Directory.Build.targets` group `Test Access` grants `$(AssemblyName).Benchmarks` beside `$(AssemblyName).Tests`, so internal stages need no per-library row
- `Rasm.Benchmarking` stays free of host SDKs, so Metal and Rhino helpers sit with their host

Metal projects declare their app settings directly:
- `TargetFramework` is `$(RepoTargetFramework)-macos$(MacOSDeploymentTarget)` (`net10.0-macos27.0`), the one net10 macOS pack at or past 27.0
- `MacOSDeploymentTarget` moves to root `Directory.Build.props`, as `Directory.Build.targets` sets it after the TFM evaluates
- `EnableDiagnostics` is true, as an optimized macOS app otherwise sets `EventSourceSupport` false and loses `JitListener`, iteration events, and counters
- `MetricsSupport` is true for the `Rasm.Metal` meter
- Bundled Apple manifests for SDK 12 drop net10 packs, and the TFM then moves to `$(BundledNETCoreAppTargetFramework)-macos`

Benchmark ids are BenchmarkDotNet full names, `<Namespace>.<Class>.<Method>(<Param>: <value>)`, and the ledger keys each series by one:
- Ids stay fixed for a series, so a changed body or input takes a new id
- Renamed ids drop their baseline, and the gate refuses the run with `missing baseline coverage`
- Parameter values print through `ToString()`: case records return a kebab id (`zip-f16-4aov-1920x1080`), enums their member
- No baseline exists yet, so the rebuild renames freely before the first `-c update`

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
- Oracles digest the case's own output in `Prepare` and again in `Verify`
- Ratios between cases (`hardSpline > easySpline * 10d`) are tests in `tests/libs/dotnet`, as setup runs once per case

Statistical validity comes from the job and the gate:
- Gated jobs force tier 1 in the JIT stage, skip warmup, and run 15 to 20 iterations of 250 ms, as dotnet/performance `RecommendedConfig` does
- Headless jobs set `LaunchCount` 3, each launch a fresh process, and the gate's round bootstrap reads launches as rounds
- In-process launches rerun the engine in one process, so `metal` and `rhino` keep `LaunchCount` 1 and a fixed case order
- Heap, dynamic PGO profiles, pipeline caches, and native pools carry across in-process cases, so a case's result depends on the cases before it
- Gate reads every `Actual` `Workload` iteration as nanoseconds per operation, outliers included
- `TooManyTestCasesValidator` caps one benchmark at 16 cases per job

Noise sources and their controls:
- Efficiency cores: macOS places threads by QoS, so `QosDiagnoser` sets `QOS_CLASS_USER_INTERACTIVE` at `BeforeEngine`, and `p_core_ratio` records placement
- Sleep and display sleep: `WakeLock` does nothing on macOS, so the executor runs the process under `caffeinate -dims`
- Throttling: battery power, Low Power Mode, and heat lower clocks, so gated runs use AC power on a dedicated runner
- Spotlight, Time Machine, and backups compete for cores and storage on a shared machine
- Rhino `Interface` runs need a visible window and an awake display, as WindowServer paces Metal drawables
- GitHub-hosted runners share hosts and expose no PMU, so they run `smoke` alone
- Tiering and dynamic PGO change code during a run, so `JitTieringMode.Force` reaches tier 1 before the actual stage
- Code and data alignment move with unrelated edits, and `--memoryRandomization` exposes an alignment-sensitive case in diagnosis
- Exporters, thread-pool work, and solver threads run beside the benchmark, and `ThreadingDiagnoser` reports their work

## [04]-[MEASUREMENTS]

Series the decoder writes for each benchmark, with unit and budget:

| [INDEX] | [SERIES]                                                 | [SOURCE]                                  | [UNIT]  | [BUDGET]                         |
| :-----: | :------------------------------------------------------- | :---------------------------------------- | :------ | :------------------------------- |
|  [01]   | `wall_ns`                                                | `Actual` `Workload` measurements          | `ns`    | Latency, rounds by launch        |
|  [02]   | `allocated_bytes`                                        | Full JSON `Memory`                        | `bytes` | Ceiling, zero tolerance at 0     |
|  [03]   | `gen0_collections`, `gen1_collections`, `gen2_collections` | Full JSON `Memory`, per operation       | Count   | Ceiling                          |
|  [04]   | `work_items`, `lock_contentions`                         | `ThreadingDiagnoser`                      | Count   | Ceiling, zero tolerance at 0     |
|  [05]   | `exceptions`                                             | `ExceptionDiagnoser`                      | Count   | Zero tolerance                   |
|  [06]   | `instructions`                                           | `CpuCounterDiagnoser`, per iteration      | Count   | Instructions                     |
|  [07]   | `cycles`, `p_core_ratio`                                 | `CpuCounterDiagnoser`, per iteration      | Count   | Latency                          |
|  [08]   | `native_footprint_bytes`, `native_peak_bytes`            | `NativeMemoryDiagnoser`, per actual stage | `bytes` | Ceiling                          |
|  [09]   | `gpu_ns`                                                 | `MetalGpuDiagnoser`, per iteration        | `ns`    | Latency                          |

CPU counters:
- `thread_selfcounts(THSC_CPI_PER_PERF_LEVEL)` returns instructions and cycles of the calling thread per CPU perf level (`hw.nperflevels`)
- `CpuCounterHandler` reads it on the benchmark thread at `WorkloadActualStart` and `WorkloadActualStop`, so samples match the `wall_ns` count
- Deltas divide by the iteration's operations, and `p_core_ratio` is perf level 0 cycles over all cycles
- `p_core_ratio` below 0.95 refuses the run, as efficiency-core cycles change the rate a comparison reads
- Cases with work on other threads (parallel solves, Metal completion) take `proc_pid_rusage(RUSAGE_INFO_V6)` totals as `process_instructions`
- `rusage_info_v6` offsets: `ri_instructions` 248, `ri_cycles` 256, `ri_pinstructions` 320, `ri_pcycles` 328
- `thread_selfcounts` is an XNU SPI (`resource_private.h`, macOS 12.4) exported by `libsystem_kernel`, and Linux hosts record no counters
- Process counts include JIT and GC threads, so single-threaded cases take the thread series alone

Native footprint:
- `native_footprint_bytes` is `ri_phys_footprint` after a blocking full GC at `AfterActualRun`, less the value at `BeforeActualRun` and less committed heap growth
- `ri_lifetime_max_phys_footprint` never falls within a process, so in-process suites read the peak of every earlier case
- `native_peak_bytes` reads `ri_interval_max_phys_footprint` (offset 280) after `proc_reset_footprint_interval(pid)` at `BeforeActualRun`
- `proc_reset_footprint_interval` is a `libsystem_kernel` export from `libproc_private.h`, and XNU accepts it for a process of the same user
- Linux hosts write `5` to `/proc/self/clear_refs` at `BeforeActualRun` and read `VmHWM` from `/proc/self/status`
- Footprint moves in whole VM pages (`Environment.SystemPageSize`), so the gate's 64-byte slack never absorbs a page and one retained page fails the ceiling
- Category `StableFootprint` turns a positive footprint delta into a failed case

Metal GPU time follows `docs/benchmarks/metal.md`, which owns `gpu_ns`, warm state, and the Metal case list:
- `MetalGpuDiagnoser` groups command buffer durations by actual iteration from the same `EngineEventSource` window
- Wall time holds CPU encoding, GPU execution, and the completion wait, and wall minus `gpu_ns` leaves host time
- Missing or failed command buffers fail the case

Measurement rules:
- `DisassemblyDiagnoser` output and EventPipe traces are evidence for diagnosis, never ledger series
- Codec writes go to a reused `RecyclableMemoryStream`, and disk reads measure a warm page cache
- Decoder drops `Allocated Memory` and `Gen*Collects` from `Metrics`, as Full JSON `Memory` holds the same values

Hosted sessions take runtime evidence from outside the process:

```bash
dotnet-counters collect --process-id <pid> --counters System.Runtime --format json --output <dir>/counters.json
dotnet-trace collect --process-id <pid> --profile dotnet-sampled-thread-time --output <dir>/session.nettrace
dotnet-trace report <dir>/session.nettrace topN
```

- `dotnet-trace collect` reads profiles `dotnet-common`, `dotnet-sampled-thread-time`, `gc-verbose`, `gc-collect`, and `database`
- `cpu-sampling` and `thread-time` belong to `dotnet-trace collect-linux`
- Counters reach `dotnet-counters` through EventSource, so the Metal app needs `EnableDiagnostics`
- Rhino load, document open, and Grasshopper solver sessions read counters this way, as their cost spans many cases

## [05]-[INTEGRATION]

`@rasm/nx-dotnet` infers target `bench` for every `Exe` referencing BenchmarkDotNet, and profiles compose the host's toolchain:

| [INDEX] | [CONFIGURATION]         | [PROFILE]                                         | [HOSTS]                     | [GATED] |
| :-----: | :---------------------- | :------------------------------------------------ | :-------------------------- | :-----: |
|  [01]   | Default                 | Host default: `headless`, `metal`, or `rhino`     | All                         |   Yes   |
|  [02]   | `update`                | Default profile, writes the baseline              | All                         |   Yes   |
|  [03]   | `smoke`                 | `Job.Dry`, same-thread in-process                 | All                         |   No    |
|  [04]   | `proxy`                 | 1 warmup, 5 iterations, memory, host toolchain    | All                         |   No    |
|  [05]   | `analysis`              | Short run, memory, disassembly at depth 3         | Headless, `metal`           |   No    |
|  [06]   | `simd`                  | Baseline, AdvSIMD or AVX2 off, intrinsics off     | Headless                    |   No    |
|  [07]   | `headless`, `interface` | Rhino `Configurations` with `Optimize`            | `rhino`                     |   Yes   |

Profile rules:
- `proxy` and `analysis` on `metal` and `rhino` take the same-thread in-process toolchain, as a macOS app TFM builds no launchable `gen.csproj`
- `simd` sets `DOTNET_Enable*` variables, which only a launched process reads, so hosted projects hold no `simd` configuration
- Rhino reads its job from `--job`, as `RhinoBenchHost` ignores `BENCH_PROFILE`

Run sequence:
1. Executor builds the project in its optimized configuration
2. Executor runs `caffeinate -dims dotnet run --no-build -- --artifacts <dir> --exporters fulljson` on macOS, adding `NxBenchArguments` and `BENCH_PROFILE`
3. Decoder refuses a report with an attached debugger or a configuration other than `RELEASE`
4. Each benchmark becomes one suite entry named by its full name, holding every series of [04]-[MEASUREMENTS]
5. Gate compares the suite with its baseline, appends ledger rows, and fails on any regression or missing coverage

Decoder and executor changes the rebuild makes:
- Measurements group by `LaunchIndex` into `rounds`, where the decoder pools launches today and `Sample.compareRounds` never runs
- One `METRICS` table maps each series to unit and budget, as the C++, Rust, and Swift decoders do
- Metric unit `B` maps to `bytes`, where the decoder passes BenchmarkDotNet's `B` through and the gate's byte slack never applies
- Diagnosers write per-iteration samples to `<artifacts>/results/<case>-samples.json` through their `Exporters`, as a `Metric` holds one number per case
- Ecosystem is the project's `BenchHost` (`dotnet`, `metal`, `rhino`), where `metal` decodes as `dotnet` today and passes the `analysis` and `simd` host checks
- Metal runs pass `gpu` from `MTLDevice.name` to `BenchGate.open`, so baselines key on the GPU
- `host` records `RuntimeVersion` and `BenchmarkDotNetVersion`, as a runtime move to 12 changes JIT and GC under one baseline key

Ledger rows in `tests/benchmarks/ledger/decision.tsv`, the one baseline store each tool's export feeds, hold:
- `timestamp`, `commit`, `suite`, `benchmark`, `metric`, `variable`, `notes`
- `baseline`, `candidate`, `delta_pct`, `p_value`
- `decision`: `keep`, `revert`, or `unchanged`
- `variable` holds the ecosystem, so a Metal row reads `metal` once ecosystem follows `BenchHost`

Thresholds the .NET executor sets, read by `Policy` in `@rasm/nx/benchmark`:

| [INDEX] | [OPTION]              | [VALUE] | [RULE]                                                         |
| :-----: | :-------------------- | :-----: | :------------------------------------------------------------- |
|  [01]   | `alpha`               | `0.05`  | Mann-Whitney U level, Benjamini-Hochberg past 10 timed metrics |
|  [02]   | `minDeltaRatio`       | `0.05`  | Median shift a latency regression needs                        |
|  [03]   | `noiseFloorNs`        |  `50`   | Absolute shift below which latency stays `unchanged`           |
|  [04]   | `tailRatio`           |  `0.1`  | P90 shift, confirmed by a bootstrap interval over rounds       |
|  [05]   | `allocTolerance`      | `0.01`  | Relative ceiling slack for allocation and count metrics        |
|  [06]   | `allocToleranceBytes` |  `64`   | Absolute slack added for metrics in unit `bytes`               |

CI lanes:

| [INDEX] | [LANE]       | [RUNNER]                      | [COMMAND]                                     | [GATED] | [STATE] |
| :-----: | :----------- | :---------------------------- | :-------------------------------------------- | :-----: | :------ |
|  [01]   | Pull request | GitHub-hosted Linux and macOS | `bench -c smoke` of affected `bench:headless` |   No    | Missing |
|  [02]   | Host tests   | Self-hosted `metal`, `rhino`  | `build`, `check` of `bench:host`              |   No    | Present |
|  [03]   | Host tests   | Self-hosted `metal`, `rhino`  | `bench -c smoke` of `bench:host`              |   No    | Missing |
|  [04]   | Main         | Dedicated Mac per host        | `nx run-many -t bench`                        |   Yes   | Missing |
|  [05]   | Workstation  | Developer Mac                 | `bench -c proxy`, `analysis`, `simd`          |   No    | Present |

- `host-tests.yml` runs on `workflow_dispatch` alone, so host smoke runs start with a host test run
- Diagnostic profiles refuse `-c update`, and a partial run filters under one (`nx bench <project> -c proxy -- --filter <glob>`)

## [06]-[PATTERNS]

Case records hold the id, setup builds the one case, and setup and cleanup both check its digest. `LutFixtures` stands for the folder's fixture class:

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
        _source = LutFixtures.Bytes(Case.Format, Case.Edge);
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, LutFixtures.Digest(Decode()));
    }

    [Benchmark]
    public ColorTransform Decode() => Case.Format.Decode(_source).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Case.Name, _expected, LutFixtures.Digest(Decode()));
}
```

Per-element operations report time per element through `OperationsPerInvoke`, with degree as the size axis. `BezierFixtures` stands for the fixture class:

```csharp
[BenchmarkCategory("Bezier")]
public class BezierVolumeBenchmarks {
    private const int Queries = 4_096;
    private BezierVolume? _volume;
    private ImmutableArray<Vector3D<double>> _queries = [];

    [Params(3, 6)]
    public int Degree { get; init; }

    [GlobalSetup]
    public void Prepare() => (_volume, _queries) = (BezierFixtures.Volume(Degree, seed: 23u), BezierFixtures.UnitQueries(Queries, seed: 31u));

    [Benchmark(OperationsPerInvoke = Queries)]
    public double At() {
        BezierVolume volume = ProceduralFixtures.Required(_volume);
        double sum = 0d;
        foreach (Vector3D<double> query in _queries.AsSpan())
            sum += volume.At(query).X;
        return sum;
    }
}
```

Host toolchains compose into every profile, so a diagnostic profile runs where the host can run. `BenchHost` stands for the host `Program` passes to `BenchmarkEntry`:

```csharp
private static Job Hosted(Job job, BenchHost host) =>
    host switch {
        BenchHost.Headless => job.WithLaunchCount(3),
        BenchHost.Metal or BenchHost.Rhino => job.WithToolchain(SameThreadInProcess),
    };
```

Counter handlers listen to `EngineEventSource` between the actual-stage signals and read the benchmark thread at each iteration's start and stop. `PerfLevelCounters.Read` stands for the `thread_selfcounts` call, and `PerfCounts` for its per-level record with subtraction and an invariant `PerOperation` text form:

```csharp
public sealed class CpuCounterHandler : EventListener, IInProcessDiagnoserHandler {
    private EventSource? _engine;
    private (PerfCounts Counts, long Operations) _start;
    private Seq<(PerfCounts Delta, long Operations)> _samples = [];

    public void Initialize(string? serializedConfig) { }

    protected override void OnEventSourceCreated(EventSource source) =>
        _engine = source.Name is EngineEventSource.SourceName ? source : _engine;

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) {
        _ = (signal, _engine) switch {
            (BenchmarkSignal.BeforeActualRun, { } engine) => Toggle(() => EnableEvents(engine, EventLevel.Informational)),
            (BenchmarkSignal.AfterActualRun, { } engine) => Toggle(() => DisableEvents(engine)),
            (BenchmarkSignal.AfterEngine, _) => Toggle(Dispose),
            _ => unit,
        };
        return default;
    }

    protected override void OnEventWritten(EventWrittenEventArgs written) =>
        (_start, _samples) = (written.EventId, written.Payload) switch {
            (EngineEventSource.WorkloadActualStartEventId, [long operations]) => ((PerfLevelCounters.Read(), operations), _samples),
            (EngineEventSource.WorkloadActualStopEventId, _) => (_start, _samples.Add((PerfLevelCounters.Read() - _start.Counts, _start.Operations))),
            _ => (_start, _samples),
        };

    public string SerializeResults() => string.Join(';', _samples.Map(static sample => sample.Delta.PerOperation(sample.Operations)));

    private static Unit Toggle(Action action) {
        action();
        return unit;
    }
}
```

Anti-patterns and their fixes:

| [INDEX] | [WRONG_FORM]                                                         | [CORRECT_FORM]                                            |
| :-----: | :------------------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | One size, one input (`DecodeSpi1dLut`, `SolveCalibrationChartFit`)   | Size axis and regime axis over domain inputs              |
|  [02]   | Size folded into a regime enum (`Stations128`, `Sextic12000Queries`) | Separate `[Params]` size and regime axes                  |
|  [03]   | Ternary choosing a prebuilt static input inside the benchmark        | `Prepare` builds the selected case into fields            |
|  [04]   | `[Arguments]` in an in-process suite                                 | `[Params]` or `[ParamsSource]`                            |
|  [05]   | Vendor call measured alone (`RenderSvgOffscreen`)                    | Rasm operation, vendor call as its comparison case        |
|  [06]   | Hand loop over per-element calls with no `OperationsPerInvoke`       | Batch operation, or `OperationsPerInvoke` at batch size   |
|  [07]   | Cross-case ratio oracle in `[GlobalSetup]`                           | Test in `tests/libs/dotnet`, case digest in setup         |
|  [08]   | Class over many library types (`UIRenderingAndTextBenchmarks`)       | One `<Type>Benchmarks` class per library type             |
|  [09]   | `ri_lifetime_max_phys_footprint` as a per-case peak                  | Interval peak after `proc_reset_footprint_interval`       |
|  [10]   | Counters across the whole actual stage                               | Per-iteration window from `EngineEventSource`             |
|  [11]   | Mean per case as a BenchmarkDotNet `Metric` gated as a ceiling       | Per-iteration samples through the diagnoser's exporter    |
|  [12]   | Out-of-process diagnostic profile on a macOS app                     | Host toolchain composed into the profile                  |
|  [13]   | `[IterationSetup]` around an operation under 100 ms                  | Reset reused state inside the benchmark                   |
|  [14]   | Benchmark renamed or its body changed under one id                   | New id, old series retired                                |

## [07]-[TARGETS]

Harness work in `Rasm.Benchmarking`, the decoder, and the executor comes before the projects:
- `CpuCounterDiagnoser` with per-iteration `instructions`, `cycles`, and `p_core_ratio` on macOS, `process_instructions` for cases with worker threads
- `QosDiagnoser` setting `QOS_CLASS_USER_INTERACTIVE` at `BeforeEngine` in every profile
- `NativeMemoryDiagnoser` reading the interval peak after `proc_reset_footprint_interval`, and series names of [04]-[MEASUREMENTS]
- Diagnoser exporters writing per-iteration samples, and `MetalGpuDiagnoser` grouping by actual iteration
- `BenchmarkConfigs` composing the host toolchain into `proxy` and `analysis`, and `LaunchCount` 3 on headless jobs
- Profile `trace`: `EventPipeProfiler(EventPipeProfile.CpuSampling, performExtraBenchmarksRun: true)`, ungated
- Decoder and executor changes of [05]-[INTEGRATION], then the friend grant, then the project split

`Rasm.Geometry.Benchmarks`:

| [INDEX] | [BENCHMARK]                         | [CASES]                                      | [MEASURES]                                         |
| :-----: | :---------------------------------- | :------------------------------------------- | :------------------------------------------------- |
|  [01]   | `BezierVolumeBenchmarks.At`         | Degree 3, 6; 4096 queries per invoke         | Basis sum over (d+1)³ control points, no allocation |
|  [02]   | `HermiteSplineBenchmarks.Tcb`       | 128, 4096 points; open, closed               | Span construction, linear in points                |
|  [03]   | `PolynomialPatchBenchmarks.Net`     | Degree 3, 11                                 | Power-to-Bernstein conversion through `HomogeneousGrid` |
|  [04]   | `AnalyticCurveBenchmarks.At`        | Trochoid, harmonic, superformula, intrinsic  | Evaluation per kind; intrinsic integrates per call |
|  [05]   | `ScalarFieldBenchmarks.Distance`    | Level, combined CSG of 4 and 32, moved       | Field tree cost, HyperJet derivatives on `Level`   |

`Rasm.Drafting.Benchmarks`:

| [INDEX] | [BENCHMARK]                       | [CASES]                                  | [MEASURES]                                   |
| :-----: | :-------------------------------- | :--------------------------------------- | :------------------------------------------- |
|  [01]   | `StandardNameBenchmarks.Renumber` | 250, 2500 sheets; 1, 12 series; others 0, 1000 | Series grouping, revalidation, collision count |
|  [02]   | `StandardNameBenchmarks.From`     | Delimited, positional layouts            | Split, compose, and round-trip check         |
|  [03]   | `TitleBlockBenchmarks.Validated`  | Valid, invalid entries; 8, 40 fields     | Field parsing and the fault path             |
|  [04]   | `SheetBenchmarks.Locate`          | Zone counts 4, 64; all edges, centering  | Zone division and lookup                     |

`Rasm.Imaging.Benchmarks`:

| [INDEX] | [BENCHMARK]                            | [CASES]                                            | [MEASURES]                                       |
| :-----: | :------------------------------------- | :------------------------------------------------- | :----------------------------------------------- |
|  [01]   | `ImageFileBenchmarks.ExrWrite`         | ZIP, PIZ, PXR24, B44A, HTJ2K32; beauty, 5 AOVs; HD, UHD | Premultiply, plane split, codec; PXR24 falls back on mixed layers |
|  [02]   | `ImageFileBenchmarks.Read`             | EXR, float TIFF, PNG with ICC                      | Reader dispatch, color conversion, orientation   |
|  [03]   | `ImageFileBenchmarks.TiffWrite`        | UInt8, UInt10, UInt16, Float32                     | `OutputDepth` saturating path against bit packing |
|  [04]   | `ImageFileBenchmarks.DocumentWrite`    | 4, 32 layers; with masks                           | Layered TIFF with a Photoshop block, per-channel parallel work |
|  [05]   | `ImageFileBenchmarks.Unassociated`     | HD, UHD                                            | Per-pixel span kernel, no allocation             |
|  [06]   | `LutFormatBenchmarks.Decode`, `Encode` | Cube, spi3d, 3dl, CLF, Hald; edges 17, 33, 65      | Text, XML, and PNG LUT parsing and rendering     |
|  [07]   | `ChartFitBenchmarks.Solve`             | 24, 140 patches; rank-deficient                    | Two SVDs and the fault path                      |

`Rasm.Metal.Benchmarks` holds the .NET cases of `docs/benchmarks/metal.md`, and internal stages (`PassGraph.Compiled`, `PipelineCache.Run`) become reachable through the friend grant.

`Rasm.UI.Benchmarks`:

| [INDEX] | [BENCHMARK]                         | [CASES]                                            | [MEASURES]                                   |
| :-----: | :---------------------------------- | :------------------------------------------------- | :------------------------------------------- |
|  [01]   | `MountBenchmarks.Create`            | 40, 400 rows; Latin, Perso-Arabic, bidi            | Cascade, layout, shaping, line breaks, scene index |
|  [02]   | `MountBenchmarks.Rehost`            | Same culture, changed culture                      | Restyle, index rebuild on culture change     |
|  [03]   | `MountBenchmarks.Show`, `Receive`   | 1, 100 changed nodes; pointer, key events          | Reconcile diff, hit test and dispatch        |
|  [04]   | `SceneHostBenchmarks.Paint`         | Full frame, damaged region; scale 1, 2             | Damage repaint through the paint cache       |
|  [05]   | `CaptureBenchmarks.Image`, `Pdf`, `Svg` | 40, 400 rows                                  | Scene capture per target                     |
|  [06]   | `AxisBenchmarks.Ticks`              | Linear, log, symlog, time, band                    | Tick generation per scale                    |
|  [07]   | `SamplesBenchmarks.Decimated`       | 100000, 10000000 samples; walk, spikes             | Min-max pyramid decimation to screen columns |

`Rasm.Telemetry.Benchmarks`:

| [INDEX] | [BENCHMARK]                       | [CASES]                                     | [MEASURES]                                     |
| :-----: | :-------------------------------- | :------------------------------------------ | :--------------------------------------------- |
|  [01]   | `ActivitySourceBenchmarks.Span`   | No listener, sampled; success, failure      | Span cost, zero allocation without a listener  |
|  [02]   | `LoggerBenchmarks.Failed`         | Error depth 1, 8; cancellation              | Cause tree unfolding                           |
|  [03]   | `JsonLinesLoggerBenchmarks.Log`   | Filtered, written; 1, 8 scope values        | NLog JSON layout per event from `JsonLinesLoggerProvider` |
|  [04]   | `FaultBenchmarks.Unless`          | Passing, failing check                      | Validation path every library takes            |

`Rasm.Rhino.Benchmarks`:

| [INDEX] | [BENCHMARK]                                     | [CASES]                                     | [MEASURES]                                    |
| :-----: | :---------------------------------------------- | :------------------------------------------ | :-------------------------------------------- |
|  [01]   | `HostsBenchmarks.Show`                          | 1000, 100000 primitives; same, new shape    | Display list lowering and native define, `Interface` |
|  [02]   | `DepthImageBenchmarks.Render`                   | HD, UHD; 1, all workers; clipping planes    | Banded parallel rasterizing, `macOS`          |
|  [03]   | `ZBufferBenchmarks.Capture`                     | Display modes; 10, 1000 samples             | Depth capture and sampling, `Interface`       |
|  [04]   | `ArchivesBenchmarks.Graph`                      | 100, 10000 objects; dangling links          | Relation readers over every table             |
|  [05]   | `ArchiveDiffBenchmarks.Of`                      | 1, 1000 changed objects                     | Graph diff                                    |
|  [06]   | `DictionaryCodecBenchmarks.ToDictionary`, `FromDictionary` | Current, older version              | Codec and upgrade path                        |
|  [07]   | `CageDefinitionBenchmarks.ToMorphControl`       | 4, 16 points per axis                       | Native cage construction                      |

`Rasm.Rhino.Modeling.Benchmarks`:

| [INDEX] | [BENCHMARK]                                    | [CASES]                                    | [MEASURES]                                    |
| :-----: | :--------------------------------------------- | :----------------------------------------- | :-------------------------------------------- |
|  [01]   | `ScalarFieldsBenchmarks.Isosurface`            | Resolution 32, 128; gyroid, CSG            | Native isosurfacer calling managed `Distance` |
|  [02]   | `BooleansBenchmarks.Solid`                     | Union, difference, intersection; 4, 32 solids | Indexed SDK call against per-operand loop  |
|  [03]   | `MeshIntersectionsBenchmarks.MeshMesh`         | Grid 40, 100; within, between              | Mesh crossings                                |
|  [04]   | `ProximityBenchmarks.Between`                  | Grid 40, 100; no limit, tight limit; threaded, serial | Closest points between meshes      |
|  [05]   | `ProximityBenchmarks.Nearest`                  | Mesh, SubD, capped extrusion, point cloud  | Per-type closest point; extrusion converts per call |
|  [06]   | `SectionsBenchmarks.Cut`, `Levels`             | 16, 256 frames; mesh, brep                 | Section curves, level contours with back-map  |
|  [07]   | `FlatteningBenchmarks.Unroll`                  | Developable strip, folded façade           | Unroll carrying curves and points             |
|  [08]   | `LoftBenchmarks.ToBreps`, `SweepDefinitionBenchmarks.ToBreps` | 4, 32 sections; variants      | Surface construction growth                   |
|  [09]   | `SearchBenchmarks.Within`                      | 1000, 100000 boxes; box, sphere regions    | RTree build and query per call                |

`Rasm.Grasshopper.Benchmarks`:

| [INDEX] | [BENCHMARK]                                  | [CASES]                                   | [MEASURES]                                   |
| :-----: | :------------------------------------------- | :---------------------------------------- | :------------------------------------------- |
|  [01]   | `SolutionsBenchmarks.Run`                    | 50, 500 components; inert, live           | Grasshopper 2 solution, process counters     |
|  [02]   | `WireGraphBenchmarks.Layers`, `Redundant`    | 100, 2000 nodes                           | Sugiyama layering, transitive reduction      |
|  [03]   | `PlacementsBenchmarks.Arrange`               | 20, 200 rows; tidy, layered, grid         | Cassowary constraint solve                   |
|  [04]   | `DocumentFilesBenchmarks.Store`, `Read`      | 50, 500 components                        | Document serialization                       |
|  [05]   | `BakesBenchmarks.Reconcile`                  | 1000, 100000 items; replace, add          | Bake reconciliation against prior objects    |

Existing benchmarks without a row retire:
- Vendor calls alone: `SdkMeshFromBreps`, `SdkSubDSubdivide`, `SdkRTreeBuildAndSearch`, `CurvePointAtSorted`, `CurvePointAtShuffled`
- Vendor calls alone: `SpatialHitTestQueries` (RBush), `SugiyamaNodeGraphLayout` (GraphShape), `RenderSvgOffscreen`, `ConvertGamutBatch`
- Vendor calls alone: `ReadFile3dmFromMemory`, `WriteFile3dmToMemory`, `PushPreviewMeshes` (`MeshParameter.UpdateDisplay`)
- Lookups: `ResolveLinePatterns`, `ResolveLetteringMetrics`
- Marshaling ablations over RhinoCommon arrays: `MarshalVertices*`

`GeometryKernelBenchmarks` and `BoundaryMarshalBenchmarks` take `[Arguments]`, which `InProcessValidator` refuses, so the Rhino project fails validation before any case runs.

## [08]-[SOURCES]

BenchmarkDotNet, `master` (nightly) against tag `v0.16.0-preview.2`:
- `src/BenchmarkDotNet/Engines/{Engine,EngineJitStage,JitListener,EngineEventSource,BenchmarkSignal}.cs`
- `src/BenchmarkDotNet/Diagnosers/{IDiagnoser,InProcessDiagnoserRouter,EventPipeProfiler,MemoryDiagnoser,ThreadingDiagnoser,RunMode}.cs`
- `src/BenchmarkDotNet/Toolchains/InProcess/{InProcessValidator,InProcessHost}.cs`, `Running/BenchmarkCase.cs`, `Detectors/OsDetector.cs`
- `src/BenchmarkDotNet/Environments/Runtimes/CoreRuntime.cs`, `Exporters/Json/JsonExporterBase.cs`, `Running/WakeLock.cs`
- `src/BenchmarkDotNet/Disassemblers/DisassemblyDiagnoser.cs`, `Extensions/ProcessExtensions.cs`, `Jobs/JobExtensions.cs`
- Commits `57600a92` (OSR revert), `6cbcdda0` (in-process priority), `3efa7757` (0.16 API tidy); pull requests #3184, #3229
- MyGet feed `benchmarkdotnet`, nuspec of the newest nightly (commit `a2905acb`)

Platform and tools:
- XNU `bsd/sys/resource_private.h` (`thread_selfcounts`), `bsd/kern/kern_resource.c` (`RLIMIT_FOOTPRINT_INTERVAL`, `gather_rusage_info`)
- XNU `libsyscall/wrappers/libproc/libproc.c` (`proc_reset_footprint_interval`), macOS SDK `sys/resource.h` (`rusage_info_v6`)
- `Microsoft.macOS.Sdk` `targets/Xamarin.Shared.Sdk.targets` (`EventSourceSupport`, `MetricsSupport` defaults)
- `dotnet/diagnostics`: `src/Tools/dotnet-trace/CommandLine/Commands/{ListProfilesCommandHandler,CollectLinuxCommand}.cs`, `src/Tools/dotnet-counters/`

Studied projects:
- `dotnet/performance`: `src/harness/BenchmarkDotNet.Extensions/` (`RecommendedConfig.cs`, `ValuesGenerator.cs`, validators), `src/tools/ResultsComparer/`
- `SixLabors/ImageSharp`: `tests/ImageSharp.Benchmarks/Config.cs`, `Config.HwIntrinsics.cs`
- `npgsql/npgsql`: `test/Npgsql.Benchmarks/TypeHandlers/TypeHandlerBenchmarks.cs`
- `App-vNext/Polly`: `bench/Polly.Core.Benchmarks/Program.cs`
- `dotnet/roslyn`: `eng/validate-benchmarks.ps1`
- `louthy/language-ext`: `LanguageExt.Benchmarks/`

Rasm:
- `tests/support/dotnet/Rasm.Benchmarking/`, `tests/support/dotnet/RhinoHost/`, `tests/benchmarks/dotnet/`
- `products/developer/nx/dotnet/{plugin.ts,executors/bench/}`, `libs/typescript/developer/nx/benchmark/{gate,policy,suite}.ts`
- `.github/ci.jq`, `.github/workflows/host-tests.yml`, `docs/benchmarks/metal.md`
