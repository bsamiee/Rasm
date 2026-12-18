using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Configs;
using BenchmarkDotNet.ConsoleArguments;
using BenchmarkDotNet.ConsoleArguments.ListBenchmarks;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters.Json;
using BenchmarkDotNet.Filters;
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

public enum BenchHost {
    Headless = 0,
    Metal = 1,
    Rhino = 2,
}

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
internal sealed partial class BenchProfile {
    private static IToolchain SameThreadInProcess { get; } = InProcessEmitToolchain.From(new InProcessEmitSettings { ExecuteOnSeparateThread = false });

    private static Job Tiered { get; } = Job.Default.WithJitTieringMode(JitTieringMode.Force);

    private static Job Measured { get; } = Tiered
        .WithLaunchCount(1)
        .WithIterationTime(TimeInterval.FromMilliseconds(250))
        .WithMaxIterationCount(20);

    private static Job Short { get; } = Tiered.WithWarmupCount(1).WithIterationCount(5);

    public static readonly BenchProfile Default = new(nameof(Default), static (host, artifactsPath, gpu)
        => Base(artifactsPath, Hosted(host is BenchHost.Metal ? Measured : Measured.WithWarmupCount(0), host).AsDefault())
            .AddDiagnoser(
                QosCollector.Default, MemoryDiagnoser.Default, ThreadingDiagnoser.Default, ExceptionDiagnoser.Default,
                new NativeMemoryCollector(), new RuntimeCollector(), new RuntimeProfiler(EventPipeProfile.Jit),
                new CpuCounterCollector(host))
            .AddDiagnoser([.. gpu.ToSeq()]));

    public static readonly BenchProfile Smoke = new(nameof(Smoke), SmokeJobs);
    public static readonly BenchProfile Proxy = new(nameof(Proxy), ProxyJobs);
    public static readonly BenchProfile Analysis = new(nameof(Analysis), AnalysisJobs);
    public static readonly BenchProfile Simd = new(nameof(Simd), SimdJobs);
    public static readonly BenchProfile Trace = new(nameof(Trace), TraceJobs);

    [UseDelegateFromConstructor]
    public partial ManualConfig Create(BenchHost host, string artifactsPath, Option<IDiagnoser> gpu);

    private static ManualConfig SmokeJobs(BenchHost _, string artifactsPath, Option<IDiagnoser> __)
        => Base(artifactsPath, Job.Dry.WithId(nameof(Smoke)).WithToolchain(SameThreadInProcess).AsDefault());

    private static ManualConfig ProxyJobs(BenchHost host, string artifactsPath, Option<IDiagnoser> _)
        => Base(artifactsPath, Hosted(Short.WithId(nameof(Proxy)), host).AsDefault()).AddDiagnoser(MemoryDiagnoser.Default);

    private static ManualConfig AnalysisJobs(BenchHost host, string artifactsPath, Option<IDiagnoser> _)
        => host is BenchHost.Rhino
            ? throw new NotSupportedException("Disassembly reads a process RhinoBenchHost shares with Rhino, so Rhino suites take no analysis profile.")
            : Base(artifactsPath, Hosted(Short.WithId(nameof(Analysis)), host).AsDefault())
                .AddDiagnoser(MemoryDiagnoser.Default, new DisassemblyDiagnoser(new DisassemblyDiagnoserConfig(maxDepth: 3, printSource: true)));

    private static ManualConfig SimdJobs(BenchHost host, string artifactsPath, Option<IDiagnoser> _)
        => (host, RuntimeInformation.ProcessArchitecture) switch {
            (not BenchHost.Headless, _) => throw new NotSupportedException(
                "SIMD ablation sets DOTNET_Enable* variables only a launched process reads, so hosted suites take no simd profile."),
            (_, Architecture.Arm64) => Ablated(artifactsPath, "NoAdvSimd", "DOTNET_EnableAdvSimd"),
            (_, Architecture.X64) => Ablated(artifactsPath, "NoAvx2", "DOTNET_EnableAvx2"),
            (_, var architecture) => throw new PlatformNotSupportedException($"SIMD ablation names no instruction set for {architecture}."),
        };

    private static ManualConfig TraceJobs(BenchHost host, string artifactsPath, Option<IDiagnoser> _)
        => Base(artifactsPath, Hosted(Short.WithId(nameof(Trace)), host).AsDefault())
            .AddDiagnoser(new RuntimeProfiler(EventPipeProfile.CpuSampling), new RuntimeCollector(), MemoryDiagnoser.Default);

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
            .AddDiagnoser(QosCollector.Default, MemoryDiagnoser.Default);

    private static ManualConfig Base(string artifactsPath, params Job[] jobs)
        => ManualConfig.CreateEmpty()
            .AddColumnProvider(DefaultColumnProviders.Instance)
            .AddLogger([.. DefaultConfig.Instance.GetLoggers()])
            .AddAnalyser([.. DefaultConfig.Instance.GetAnalysers()])
            .AddValidator([.. DefaultConfig.Instance.GetValidators()])
            .WithArtifactsPath(artifactsPath)
            .WithBuildTimeout(Timeout.InfiniteTimeSpan)
            .WithOptions(ConfigOptions.DontOverwriteResults)
            .AddColumn(StatisticColumn.OperationsPerSecond, StatisticColumn.Median, StatisticColumn.P90, StatisticColumn.P95)
            .AddExporter(JsonExporter.Full)
            .AddJob(jobs)
            .AddValidator(new BenchmarkCases(limit: 16))
            .AddValidator(jobs.Any(static job => job.Infrastructure.Toolchain is { IsInProcess: true }) ? [InProcessValidator.FailOnError] : []);
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class BenchmarkCases(int limit) : IValidator {
    public bool TreatsWarningsAsErrors => true;

    public IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => validationParameters.Benchmarks
            .GroupBy(static benchmark => (benchmark.Descriptor, Job: benchmark.Job.ResolvedId))
            .SelectMany(group => {
                string method = group.Key.Descriptor.DisplayInfo;
                Seq<BenchmarkCase> cases = toSeq(group);
                return Seq<Option<string>>(
                        group.Key.Descriptor.Categories.Length is 0 ? Some($"Benchmark '{method}' must declare a category.") : None,
                        cases.Count > limit
                            ? Some(string.Create(CultureInfo.InvariantCulture, $"Benchmark '{method}' has {cases.Count} cases for job '{group.Key.Job}', exceeding {limit}."))
                            : None)
                    .Somes()
                    .Map(message => new BenchmarkDotNet.Validators.ValidationError(isCritical: true, message, group.First()))
                    .AsEnumerable()
                    .Concat(group.GroupBy(static benchmark => benchmark.Parameters.DisplayInfo, StringComparer.Ordinal)
                        .Where(static cases => cases.Skip(1).Any())
                        .Select(cases => new BenchmarkDotNet.Validators.ValidationError(isCritical: true,
                            $"Duplicate benchmark arguments '{cases.Key}' on '{method}' for job '{group.Key.Job}'.", cases.First())));
            }).ToAsyncEnumerable();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class BenchmarkEntry {
    public static async Task<int> RunAsync(Assembly assembly, string[] args, BenchHost host, string? launchDirectory = null,
        IFilter? filter = null, Func<IO<int>, IO<int>>? session = null) {
        string name = assembly.GetName().Name ?? AppDomain.CurrentDomain.FriendlyName;
        string path = Environment.GetEnvironmentVariable("ARTIFACTS_DIR") switch {
            { Length: > 0 } artifacts => Path.Combine(Path.GetFullPath(artifacts, launchDirectory ?? Environment.CurrentDirectory), "dotnet", "bench", name),
            _ => Path.Combine(AppContext.BaseDirectory, "bench", name),
        };
        BenchProfile profile = Optional(Environment.GetEnvironmentVariable("BENCH_PROFILE")).Map(static value => value.Trim()).Filter(static value => value.Length > 0).Match(
            Some: static value => BenchProfile.TryGet(value, out BenchProfile? found)
                ? found
                : throw new ArgumentException(
                    $"Unknown benchmark profile '{value}'. Expected one of: {string.Join(", ", BenchProfile.Items.Select(static item => item.Key))}.", nameof(value)),
            None: static () => BenchProfile.Default);
        using MetalGpuCollector? gpu = host is BenchHost.Metal && profile == BenchProfile.Default ? new() : null;
        ManualConfig config = profile.Create(host, path, Optional<IDiagnoser>(gpu));
        _ = Optional(filter).Iter(selected => config.AddFilter(selected));
        (bool parsed, _, CommandLineOptions? options) = ConfigParser.Parse(args, NullLogger.Instance, config);
        BenchmarkSwitcher switcher = BenchmarkSwitcher.FromAssembly(assembly);
        bool informational = options is { PrintInformation: true } or { ListBenchmarkCaseMode: not ListBenchmarkCaseMode.Disabled };
        bool filtered = options is not null
            && (options.Filters.Any() || options.AttributeNames.Any() || options.AllCategories.Any() || options.AnyCategories.Any() || options.AnyJobCategories.Any());

        async Task<int> RunCasesAsync(CancellationToken token) {
            Summary[] summaries = [.. options is not null && !filtered
                ? await switcher.RunAllAsync(config, args, token).ConfigureAwait(false)
                : await switcher.RunAsync(args, config, token).ConfigureAwait(false)];
            return summaries.Length > 0 && summaries.All(static summary =>
                !summary.HasCriticalValidationErrors && !summary.Reports.IsEmpty &&
                summary.Reports.All(static report => report is { Success: true, ResultStatistics: not null })) ? 0 : 1;
        }

        try {
            return session switch {
                _ when !parsed || options is null || informational =>
                    ignore(await switcher.RunAsync(args, config, CancellationToken.None).ConfigureAwait(false)).Return(parsed && options is not null ? 0 : 1),
                null => await RunCasesAsync(CancellationToken.None).ConfigureAwait(false),
                { } hosted => await hosted(IO.liftAsync(environment => RunCasesAsync(environment.Token))).RunAsync(CancellationToken.None).ConfigureAwait(false),
            };
        } catch (OperationCanceledException interrupted) when (interrupted.CancellationToken.IsCancellationRequested) {
            return 130;
        }
    }
}
