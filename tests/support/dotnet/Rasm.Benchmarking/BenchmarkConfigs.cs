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
using Perfolizer.Horology;

namespace Rasm.Benchmarking;

public enum BenchHost {
    Headless = 0,
    Metal = 1,
    Rhino = 2,
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
public sealed partial class BenchProfile {
    public static readonly BenchProfile Default = new(nameof(Default), GatedJobs);
    public static readonly BenchProfile Smoke = new(nameof(Smoke), SmokeJobs);
    public static readonly BenchProfile Proxy = new(nameof(Proxy), ProxyJobs);
    public static readonly BenchProfile Analysis = new(nameof(Analysis), AnalysisJobs);
    public static readonly BenchProfile Simd = new(nameof(Simd), SimdJobs);
    public static readonly BenchProfile Trace = new(nameof(Trace), TraceJobs);

    [UseDelegateFromConstructor]
    public partial ManualConfig Create(BenchHost host, string artifactsPath);

    private static IToolchain SameThreadInProcess { get; } = InProcessEmitToolchain.From(new InProcessEmitSettings { ExecuteOnSeparateThread = false });

    private static Job Tiered { get; } = Job.Default.WithJitTieringMode(JitTieringMode.Force);

    private static Job Measured { get; } = Tiered
        .WithLaunchCount(1)
        .WithIterationTime(TimeInterval.FromMilliseconds(250))
        .WithMinIterationCount(15)
        .WithMaxIterationCount(20);

    private static Job Short { get; } = Tiered.WithWarmupCount(1).WithIterationCount(5);

    private static ManualConfig GatedJobs(BenchHost host, string artifactsPath)
        => Base(artifactsPath, Hosted(host is BenchHost.Metal ? Measured : Measured.WithWarmupCount(0), host).AsDefault())
            .AddDiagnoser(
                QosDiagnoser.Default, MemoryDiagnoser.Default, ThreadingDiagnoser.Default, ExceptionDiagnoser.Default,
                new NativeMemoryDiagnoser(), new RuntimeDiagnoser(), new RuntimeProfiler(EventPipeProfile.Jit),
                new CpuCounterDiagnoser(host))
            .AddDiagnoser(host is BenchHost.Metal ? [MetalGpuDiagnoser.Active] : []);

    private static ManualConfig SmokeJobs(BenchHost _, string artifactsPath)
        => Base(artifactsPath, Job.Dry.WithId(nameof(Smoke)).WithToolchain(SameThreadInProcess).AsDefault());

    private static ManualConfig ProxyJobs(BenchHost host, string artifactsPath)
        => Base(artifactsPath, Hosted(Short.WithId(nameof(Proxy)), host).AsDefault()).AddDiagnoser(MemoryDiagnoser.Default);

    private static ManualConfig AnalysisJobs(BenchHost host, string artifactsPath)
        => host is BenchHost.Rhino
            ? throw new NotSupportedException("Disassembly reads a process RhinoBenchHost shares with Rhino, so Rhino suites take no analysis profile.")
            : Base(artifactsPath, Hosted(Short.WithId(nameof(Analysis)), host).AsDefault())
                .AddDiagnoser(MemoryDiagnoser.Default, new DisassemblyDiagnoser(new DisassemblyDiagnoserConfig(maxDepth: 3, printSource: true)));

    private static ManualConfig SimdJobs(BenchHost host, string artifactsPath)
        => (host, RuntimeInformation.ProcessArchitecture) switch {
            (not BenchHost.Headless, _) => throw new NotSupportedException("SIMD ablation sets DOTNET_Enable* variables only a launched process reads, so hosted suites take no simd profile."),
            (_, Architecture.Arm64) => Ablated(artifactsPath, "NoAdvSimd", "DOTNET_EnableAdvSimd"),
            (_, Architecture.X64) => Ablated(artifactsPath, "NoAvx2", "DOTNET_EnableAvx2"),
            (_, var architecture) => throw new PlatformNotSupportedException($"SIMD ablation names no instruction set for {architecture}."),
        };

    private static ManualConfig TraceJobs(BenchHost host, string artifactsPath)
        => Base(artifactsPath, Hosted(Short.WithId(nameof(Trace)), host).AsDefault()).AddDiagnoser(new RuntimeProfiler(EventPipeProfile.CpuSampling), new RuntimeDiagnoser(), MemoryDiagnoser.Default);

    private static Job Hosted(Job job, BenchHost host)
        => host switch {
            BenchHost.Headless => job,
            BenchHost.Metal or BenchHost.Rhino => job.WithToolchain(SameThreadInProcess),
        };

    private static ManualConfig Ablated(string artifactsPath, string id, string variable)
        => Base(artifactsPath,
            Measured.WithWarmupCount(0).WithId("BaselineSimd").AsBaseline(),
            Measured.WithWarmupCount(0).WithId(id).WithEnvironmentVariable(new EnvironmentVariable(variable, "0")),
            Measured.WithWarmupCount(0).WithId("Scalar").WithEnvironmentVariable(new EnvironmentVariable("DOTNET_EnableHWIntrinsic", "0")))
            .AddDiagnoser(QosDiagnoser.Default, MemoryDiagnoser.Default);

    private static ManualConfig Base(string artifactsPath, params Job[] jobs)
        => ManualConfig.Create(DefaultConfig.Instance)
            .WithArtifactsPath(artifactsPath)
            .WithOptions(ConfigOptions.DontOverwriteResults)
            .AddColumn(StatisticColumn.OperationsPerSecond, StatisticColumn.Median, StatisticColumn.P90, StatisticColumn.P95, StatisticColumn.StdDev)
            .AddExporter(JsonExporter.Full)
            .AddJob(jobs)
            .AddValidator(new BenchmarkCases(limit: 16))
            .AddValidator(jobs.Any(static job => job.Infrastructure.Toolchain is { IsInProcess: true }) ? [InProcessValidator.FailOnError] : []);
}
