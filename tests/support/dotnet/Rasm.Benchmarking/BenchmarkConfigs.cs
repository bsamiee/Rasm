using System.Runtime.InteropServices;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Configs;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters.Json;
using BenchmarkDotNet.Jobs;
using BenchmarkDotNet.Toolchains;
using BenchmarkDotNet.Toolchains.InProcess;
using BenchmarkDotNet.Toolchains.InProcess.Emit;
using BenchmarkDotNet.Validators;
using Perfolizer.Horology;

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

public enum BenchHost {
    Headless = 0,
    Metal = 1,
    Rhino = 2,
}

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
public sealed partial class BenchProfile {
    public static readonly BenchProfile Default = new("default", BenchmarkConfigs.Gated);
    public static readonly BenchProfile Smoke = new("smoke", BenchmarkConfigs.Smoke);
    public static readonly BenchProfile Proxy = new("proxy", BenchmarkConfigs.Proxy);
    public static readonly BenchProfile Analysis = new("analysis", BenchmarkConfigs.Analysis);
    public static readonly BenchProfile Simd = new("simd", BenchmarkConfigs.Simd);
    public static readonly BenchProfile Trace = new("trace", BenchmarkConfigs.Trace);

    [UseDelegateFromConstructor]
    public partial ManualConfig Create(BenchHost host, string artifactsPath);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class BenchmarkConfigs {

    // --- [JOBS]

    public static IToolchain SameThreadInProcess { get; } = InProcessEmitToolchain.From(new InProcessEmitSettings { ExecuteOnSeparateThread = false });

    private static Job Tiered { get; } = Job.Default.WithJitTieringMode(JitTieringMode.Force);

    private static Job Measured { get; } = Tiered
        .WithLaunchCount(1)
        .WithIterationTime(TimeInterval.FromMilliseconds(250))
        .WithMinIterationCount(15)
        .WithMaxIterationCount(20);

    private static Job Short { get; } = Tiered.WithWarmupCount(1).WithIterationCount(5);

    // --- [PROFILES]

    internal static ManualConfig Gated(BenchHost host, string artifactsPath)
        => Diagnosed(host, artifactsPath).AddJob(Hosted(host switch {
            BenchHost.Headless or BenchHost.Rhino => Measured.WithWarmupCount(0),
            BenchHost.Metal => Measured,
        }, host).AsDefault());

    internal static ManualConfig Smoke(BenchHost _, string artifactsPath)
        => Base(inProcess: true, artifactsPath).AddJob(Job.Dry.WithId(nameof(Smoke)).WithToolchain(SameThreadInProcess).AsDefault());

    internal static ManualConfig Proxy(BenchHost host, string artifactsPath)
        => Base(host is not BenchHost.Headless, artifactsPath).AddJob(Hosted(Short.WithId(nameof(Proxy)), host).AsDefault()).AddDiagnoser(MemoryDiagnoser.Default);

    internal static ManualConfig Analysis(BenchHost host, string artifactsPath)
        => host is BenchHost.Rhino
            ? throw new NotSupportedException("Disassembly reads a process RhinoBenchHost shares with Rhino, so Rhino suites take no analysis profile.")
            : Base(host is not BenchHost.Headless, artifactsPath)
                .AddJob(Hosted(Short.WithId(nameof(Analysis)), host).AsDefault())
                .AddDiagnoser(MemoryDiagnoser.Default, new DisassemblyDiagnoser(new DisassemblyDiagnoserConfig(maxDepth: 3, printSource: true)));

    internal static ManualConfig Simd(BenchHost host, string artifactsPath)
        => (host, RuntimeInformation.ProcessArchitecture) switch {
            (not BenchHost.Headless, _) => throw new NotSupportedException("SIMD ablation sets DOTNET_Enable* variables only a launched process reads, so hosted suites take no simd profile."),
            (_, Architecture.Arm64) => Ablated(artifactsPath, "NoAdvSimd", "DOTNET_EnableAdvSimd"),
            (_, Architecture.X64) => Ablated(artifactsPath, "NoAvx2", "DOTNET_EnableAvx2"),
            (_, var architecture) => throw new PlatformNotSupportedException($"SIMD ablation names no instruction set for {architecture}."),
        };

    internal static ManualConfig Trace(BenchHost host, string artifactsPath)
        => Base(host is not BenchHost.Headless, artifactsPath).AddJob(Hosted(Short.WithId(nameof(Trace)), host).AsDefault()).AddDiagnoser(new RuntimeProfiler(EventPipeProfile.CpuSampling), RuntimeDiagnoser.Default, MemoryDiagnoser.Default);

    // --- [COMPOSITION]

    private static Job Hosted(Job job, BenchHost host)
        => host switch {
            BenchHost.Headless => job,
            BenchHost.Metal or BenchHost.Rhino => job.WithToolchain(SameThreadInProcess),
        };

    private static ManualConfig Ablated(string artifactsPath, string id, string variable)
        => Base(inProcess: false, artifactsPath)
            .AddJob(Measured.WithWarmupCount(0).WithId("BaselineSimd").AsBaseline())
            .AddJob(Measured.WithWarmupCount(0).WithId(id).WithEnvironmentVariable(new EnvironmentVariable(variable, "0")))
            .AddJob(Measured.WithWarmupCount(0).WithId("Scalar").WithEnvironmentVariable(new EnvironmentVariable("DOTNET_EnableHWIntrinsic", "0")))
            .AddDiagnoser(QosDiagnoser.Default, MemoryDiagnoser.Default);

    private static ManualConfig Diagnosed(BenchHost host, string artifactsPath)
        => Base(host is not BenchHost.Headless, artifactsPath)
            .AddDiagnoser(
                QosDiagnoser.Default, MemoryDiagnoser.Default, ThreadingDiagnoser.Default, ExceptionDiagnoser.Default,
                NativeMemoryDiagnoser.Default, RuntimeDiagnoser.Default, new RuntimeProfiler(EventPipeProfile.Jit),
                host is BenchHost.Rhino ? CpuCounterDiagnoser.Dispatched : CpuCounterDiagnoser.Default)
            .AddDiagnoser(host is BenchHost.Metal ? [MetalGpuDiagnoser.Active] : []);

    private static ManualConfig Base(bool inProcess, string artifactsPath)
        => ManualConfig.Create(DefaultConfig.Instance)
            .WithArtifactsPath(artifactsPath)
            .WithOptions(ConfigOptions.DontOverwriteResults)
            .AddColumn(StatisticColumn.OperationsPerSecond, StatisticColumn.Median, StatisticColumn.P90, StatisticColumn.P95, StatisticColumn.StdDev)
            .AddExporter(JsonExporter.Full)
            .AddValidator(JitOptimizationsValidator.FailOnError, DeferredExecutionValidator.FailOnError, MandatoryCategoryValidator.FailOnError, TooManyTestCasesValidator.FailOnError, UniqueArgumentsValidator.FailOnError)
            .AddValidator(inProcess ? [InProcessValidator.FailOnError] : []);
}
