using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics.Metrics;
using System.Reflection;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Configs;
using BenchmarkDotNet.ConsoleArguments;
using BenchmarkDotNet.ConsoleArguments.ListBenchmarks;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters.Json;
using BenchmarkDotNet.Jobs;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;
using BenchmarkDotNet.Toolchains;
using BenchmarkDotNet.Toolchains.InProcess;
using BenchmarkDotNet.Toolchains.InProcess.Emit;
using BenchmarkDotNet.Validators;
using Perfolizer.Horology;

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record BenchHost {
    public sealed record Headless : BenchHost;
    public sealed record Metal(TimeProvider Clock) : BenchHost;
    public sealed record Rhino : BenchHost;
}

internal enum BenchProfile {
    Default = 0,
    Proxy = 1,
    Analysis = 2,
    Simd = 3,
    Trace = 4,
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class PerformanceCoreEngineFactory : IEngineFactory {
    public IEngine Create(EngineParameters engineParameters) => new PerformanceCoreEngine(new EngineFactory().Create(engineParameters));
}

file sealed class PerformanceCoreEngine(IEngine engine) : IEngine {
    public async ValueTask<RunResults> RunAsync() {
        using IDisposable raised = DarwinKernel.RaiseThreadPriority();
        return await engine.RunAsync().ConfigureAwait(false);
    }
}

file sealed class HostThreadValidator : IValidator {
    internal static IToolchain HostThread { get; } = InProcessEmitToolchain.From(new InProcessEmitSettings { ExecuteOnSeparateThread = false });

    public bool TreatsWarningsAsErrors => true;

    public IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => validationParameters.Benchmarks
            .Where(static benchmark => !HostThread.Equals(benchmark.Job.Infrastructure.Toolchain))
            .Select(static benchmark => new BenchmarkDotNet.Validators.ValidationError(isCritical: true, "This suite runs inside its host, so it takes no runtime or toolchain option.", benchmark))
            .ToAsyncEnumerable();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class BenchmarkEntry {
    public static int Run(Assembly assembly, string[] args, BenchHost host, IConfig? additions = null) {
        BenchProfile profile = Enum.Parse<BenchProfile>(Environment.GetEnvironmentVariable("BENCH_PROFILE") is { Length: > 0 } named ? named : nameof(BenchProfile.Default), ignoreCase: true);
        ManualConfig config = ManualConfig.CreateEmpty()
            .AddColumnProvider(DefaultColumnProviders.Instance)
            .AddColumn(StatisticColumn.OperationsPerSecond, StatisticColumn.Median, StatisticColumn.P90, StatisticColumn.P95)
            .AddLogger([.. DefaultConfig.Instance.GetLoggers()])
            .AddAnalyser([.. DefaultConfig.Instance.GetAnalysers()])
            .AddValidator([.. DefaultConfig.Instance.GetValidators()])
            .AddValidator(host is BenchHost.Headless ? [] : [new HostThreadValidator(), InProcessValidator.FailOnError])
            .AddDiagnoser(Diagnosers(profile, host))
            .AddExporter(JsonExporter.Full)
            .AddJob(Jobs(profile, host))
            .WithBuildTimeout(Timeout.InfiniteTimeSpan)
            .WithArtifactsPath(Path.Join(Environment.GetEnvironmentVariable("ARTIFACTS_DIR") is { Length: > 0 } artifacts ? Path.Join(artifacts, "dotnet") : AppContext.BaseDirectory,
                "bench", assembly.GetName().Name));
        _ = Optional(additions).Iter(config.Add);

        using MeterListener? commands = host is BenchHost.Metal metal ? MetalGpuDiagnoser.Listen(metal.Clock) : null;
        Summary[] summaries = BenchmarkRunner.Run(assembly, config, args, CancellationToken.None);
        bool listed = ConfigParser.Parse(args, NullLogger.Instance).options is { PrintInformation: true } or { ListBenchmarkCaseMode: not ListBenchmarkCaseMode.Disabled };
        return listed || (summaries.Length > 0 && summaries.All(static summary => !summary.Reports.IsEmpty && summary.Reports.All(static report => report.Success))) ? 0 : 1;
    }

    private static IDiagnoser[] Diagnosers(BenchProfile profile, BenchHost host) {
        CaseDiagnoser<CpuCounterHandler> counters = new(benchmark => host is BenchHost.Rhino || benchmark.Descriptor.HasCategory(CpuCounterDiagnoser.ProcessCounters)
            || benchmark.Descriptor.WorkloadMethod.ReturnType.GetMethod(nameof(Task.GetAwaiter)) is not null ? CpuCounterDiagnoser.ProcessCounters : null);
        return (profile, host) switch {
            (BenchProfile.Default, BenchHost.Metal) => [.. Diagnosers(profile, new BenchHost.Headless()), new CaseDiagnoser<MetalGpuHandler>()],
            (BenchProfile.Default, _) => [
                MemoryDiagnoser.Default, ThreadingDiagnoser.Default, ExceptionDiagnoser.Default,
                new AllocationProfiler(EventPipeProfile.Jit), new CaseDiagnoser<NativeMemoryHandler>(), counters,
            ],
            (BenchProfile.Trace, _) => [MemoryDiagnoser.Default, new AllocationProfiler(EventPipeProfile.CpuSampling), counters],
            (BenchProfile.Analysis, BenchHost.Rhino) => throw new NotSupportedException("Disassembly reads the process a suite shares with Rhino, so Rhino suites take no analysis profile."),
            (BenchProfile.Analysis, _) => [MemoryDiagnoser.Default, new DisassemblyDiagnoser(new DisassemblyDiagnoserConfig(maxDepth: 3, printSource: true))],
            (BenchProfile.Proxy or BenchProfile.Simd, _) => [MemoryDiagnoser.Default],
        };
    }

    private static Job[] Jobs(BenchProfile profile, BenchHost host) {
        Job tiered = Job.Default.WithJitTieringMode(JitTieringMode.Force);
        Job placed = OperatingSystem.IsMacOS() ? tiered.WithEngineFactory(new PerformanceCoreEngineFactory()) : tiered;
        Job hosted = host is BenchHost.Headless ? placed : placed.WithToolchain(HostThreadValidator.HostThread);
        Job warmed = hosted.WithLaunchCount(1).WithIterationTime(TimeInterval.FromMilliseconds(250)).WithMaxIterationCount(20);
        Job measured = warmed.WithWarmupCount(0);
        return (profile, host) switch {
            (BenchProfile.Default, BenchHost.Metal) => [warmed.AsDefault()],
            (BenchProfile.Default, _) => [measured.AsDefault()],
            (BenchProfile.Simd, BenchHost.Headless) => [
                measured.WithId("BaselineSimd").AsBaseline(),
                measured.WithId("Scalar").WithEnvironmentVariable("DOTNET_EnableHWIntrinsic", "0"),
                .. RuntimeInformation.ProcessArchitecture is Architecture.X64 ? Seq(measured.WithId("NoAVX2").WithEnvironmentVariable("DOTNET_EnableAVX2", "0")) : [],
            ],
            (BenchProfile.Simd, _) => throw new NotSupportedException("SIMD ablation gives each job a process of its own, and a hosted suite runs inside its host."),
            (BenchProfile.Proxy or BenchProfile.Analysis or BenchProfile.Trace, _) => [hosted.WithWarmupCount(1).WithIterationCount(5).WithId(profile.ToString()).AsDefault()],
        };
    }
}
