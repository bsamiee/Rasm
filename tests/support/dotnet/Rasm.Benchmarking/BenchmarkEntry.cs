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
using BenchmarkDotNet.Environments;
using BenchmarkDotNet.Exporters.Json;
using BenchmarkDotNet.Filters;
using BenchmarkDotNet.Jobs;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;
using BenchmarkDotNet.Toolchains;
using BenchmarkDotNet.Toolchains.InProcess;
using BenchmarkDotNet.Toolchains.InProcess.Emit;
using BenchmarkDotNet.Toolchains.InProcess.NoEmit;
using BenchmarkDotNet.Validators;
using Perfolizer.Horology;
using Rasm.Testing;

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

    private static IToolchain SameThreadNoEmit { get; } = InProcessNoEmitToolchain.From(new InProcessNoEmitSettings { ExecuteOnSeparateThread = false });

    private static Job Tiered { get; } = Job.Default.WithJitTieringMode(JitTieringMode.Force);

    private static IterationEngineFactory Iterations { get; } = new();

    private static IEngineFactory MeasuredEngine { get; } = OperatingSystem.IsMacOS() ? new InteractiveEngineFactory() : Iterations;

    private static Job Measured { get; } = Tiered
        .WithLaunchCount(1)
        .WithIterationTime(TimeInterval.FromMilliseconds(250))
        .WithMaxIterationCount(20);

    private static Job Short { get; } = Tiered.WithWarmupCount(1).WithIterationCount(5);

    public static readonly BenchProfile Default = new(nameof(Default), static (host, artifactsPath)
        => Base(artifactsPath, Hosted((host is BenchHost.Metal ? Measured : Measured.WithWarmupCount(0)).WithEngineFactory(MeasuredEngine), host).AsDefault())
            .AddDiagnoser(
                MemoryDiagnoser.Default, ThreadingDiagnoser.Default, ExceptionDiagnoser.Default,
                new NativeMemoryCollector(), new RuntimeCollector(), new RuntimeProfiler(EventPipeProfile.Jit),
                new CpuCounterCollector(host)));

    public static readonly BenchProfile Smoke = new(nameof(Smoke), SmokeJobs);
    public static readonly BenchProfile Proxy = new(nameof(Proxy), ProxyJobs);
    public static readonly BenchProfile Analysis = new(nameof(Analysis), AnalysisJobs);
    public static readonly BenchProfile Simd = new(nameof(Simd), SimdJobs);
    public static readonly BenchProfile Trace = new(nameof(Trace), TraceJobs);

    [UseDelegateFromConstructor]
    public partial ManualConfig Create(BenchHost host, string artifactsPath);

    internal static bool UsesHostThread(Job job)
        => job.Infrastructure.Toolchain is { } toolchain
            && (SameThreadInProcess.Equals(toolchain) || SameThreadNoEmit.Equals(toolchain));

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
            (not BenchHost.Headless, _) => throw new NotSupportedException(
                "SIMD ablation sets DOTNET_Enable* variables only a launched process reads, so hosted suites take no simd profile."),
            (_, Architecture.Arm64) => Ablated(artifactsPath, "NoAdvSimd", "DOTNET_EnableAdvSimd"),
            (_, Architecture.X64) => Ablated(artifactsPath, "NoAvx2", "DOTNET_EnableAvx2"),
            (_, var architecture) => throw new PlatformNotSupportedException($"SIMD ablation names no instruction set for {architecture}."),
        };

    private static ManualConfig TraceJobs(BenchHost host, string artifactsPath)
        => Base(artifactsPath, Hosted(Short.WithEngineFactory(Iterations).WithId(nameof(Trace)), host).AsDefault())
            .AddDiagnoser(new RuntimeProfiler(EventPipeProfile.CpuSampling), new RuntimeCollector(), MemoryDiagnoser.Default);

    private static Job Hosted(Job job, BenchHost host)
        => host switch {
            BenchHost.Headless => job,
            BenchHost.Metal or BenchHost.Rhino => job.WithToolchain(SameThreadInProcess),
        };

    private static ManualConfig Ablated(string artifactsPath, string id, string variable) {
        Job measured = (OperatingSystem.IsMacOS() ? Measured.WithEngineFactory(MeasuredEngine) : Measured).WithWarmupCount(0);
        return Base(artifactsPath,
            measured.WithId("BaselineSimd").AsBaseline(),
            measured.WithId(id).WithEnvironmentVariable(new EnvironmentVariable(variable, "0")),
            measured.WithId("Scalar").WithEnvironmentVariable(new EnvironmentVariable("DOTNET_EnableHWIntrinsic", "0")))
            .AddDiagnoser(MemoryDiagnoser.Default);
    }

    private static ManualConfig Base(string artifactsPath, params Job[] jobs)
        => ManualConfig.CreateEmpty()
            .AddColumnProvider(DefaultColumnProviders.Instance)
            .AddLogger([.. DefaultConfig.Instance.GetLoggers()])
            .AddAnalyser([.. DefaultConfig.Instance.GetAnalysers()])
            .AddValidator([.. DefaultConfig.Instance.GetValidators()])
            .WithArtifactsPath(artifactsPath)
            .WithBuildTimeout(Timeout.InfiniteTimeSpan)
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
                return Seq(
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
        IFilter? filter = null, Func<IO<int>, IO<int>>? session = null, CancellationToken cancellationToken = default) {
        if (cancellationToken.IsCancellationRequested)
            return 130;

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
        ManualConfig config = profile.Create(host, path);
        _ = Optional(filter).Iter(selected => config.AddFilter(selected));
        try {
            string[] capturedArgs = [.. args];
            using TemporaryFolder? responseFiles = capturedArgs.Any(static arg => arg.StartsWith('@')) ? new() : null;
            if (responseFiles is not null && !await CaptureResponseFilesAsync(capturedArgs, responseFiles, cancellationToken).ConfigureAwait(false))
                return cancellationToken.IsCancellationRequested ? 130 : 1;

            LogCapture diagnostics = new();
            (bool parsed, IConfig? commandLine, CommandLineOptions? options) = ConfigParser.Parse(capturedArgs, diagnostics, config);
            cancellationToken.ThrowIfCancellationRequested();

            bool nativeReplay = parsed && commandLine is not null && options is { PrintInformation: false }
                && (host is BenchHost.Headless || options.ListBenchmarkCaseMode is not ListBenchmarkCaseMode.Disabled);
            if (!nativeReplay)
                foreach (OutputLine line in diagnostics.CapturedOutput)
                    ConsoleLogger.Default.Write(line.Kind, line.Text);

            if (!parsed || commandLine is null || options is null)
                return 1;

            if (options.PrintInformation) {
                ConsoleLogger.Default.WriteLine(HostEnvironmentInfo.GetInformation());
                return cancellationToken.IsCancellationRequested ? 130 : 0;
            }
            if (options.ListBenchmarkCaseMode is not ListBenchmarkCaseMode.Disabled) {
                _ = await BenchmarkRunner.RunAsync(assembly, config, capturedArgs, cancellationToken).ConfigureAwait(false);
                return cancellationToken.IsCancellationRequested ? 130 : 0;
            }

            ManualConfig? hostedConfig = host is BenchHost.Headless ? null : ManualConfig.Union(config, commandLine);
            if (hostedConfig is not null) {
                if (hostedConfig.GetJobs().FirstOrDefault(static job => !BenchProfile.UsesHostThread(job)) is { } incompatible) {
                    ConsoleLogger.Default.WriteLineError(HostThreadRequired(host, incompatible.ResolvedId));
                    return 1;
                }
                if (options.ApplesToApples) {
                    ConsoleLogger.Default.WriteLineError("Apples-to-apples comparison requires multiple jobs. Use a headless suite for that comparison.");
                    return 1;
                }
            }

            using MetalGpuCollector? gpu = host is BenchHost.Metal && profile == BenchProfile.Default ? new() : null;
            if (gpu is not null)
                _ = hostedConfig?.AddDiagnoser(gpu);

            async Task<int> RunCasesAsync(CancellationToken token) {
                token.ThrowIfCancellationRequested();
                Summary[] summaries = hostedConfig is null
                    ? await BenchmarkRunner.RunAsync(assembly, config, capturedArgs, token).ConfigureAwait(false)
                    : await RunHostedAsync(assembly, hostedConfig, host, token).ConfigureAwait(false);
                token.ThrowIfCancellationRequested();
                return summaries.Length > 0 && summaries.All(static summary =>
                    !summary.HasCriticalValidationErrors && !summary.Reports.IsEmpty &&
                    summary.Reports.All(static report => report is { Success: true, ResultStatistics: not null })) ? 0 : 1;
            }

            async ValueTask<int> RunSessionAsync(Func<IO<int>, IO<int>> hosted) {
                using CancellationTokenSource lifetime = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
                using EnvIO scope = EnvIO.New(token: lifetime.Token, source: lifetime);
                return await hosted(IO.liftAsync(environment => RunCasesAsync(environment.Token))).RunAsync(scope).ConfigureAwait(false);
            }

            int exitCode = session is null ? await RunCasesAsync(cancellationToken).ConfigureAwait(false) : await RunSessionAsync(session).ConfigureAwait(false);
            return cancellationToken.IsCancellationRequested ? 130 : exitCode;
        } catch (OperationCanceledException interrupted) when (cancellationToken.IsCancellationRequested || interrupted.CancellationToken.IsCancellationRequested) {
            return 130;
        }
    }

    private static async ValueTask<bool> CaptureResponseFilesAsync(string[] args, TemporaryFolder folder, CancellationToken cancellationToken) {
        for (int index = 0; index < args.Length; index++) {
            if (!args[index].StartsWith('@'))
                continue;

            cancellationToken.ThrowIfCancellationRequested();
            string source = args[index][1..];
            string snapshot = Path.Combine(folder.FullName, index.ToString(CultureInfo.InvariantCulture));
            try {
                using FileStream input = File.OpenRead(source);
                using FileStream output = File.Create(snapshot);
                await input.CopyToAsync(output, cancellationToken).ConfigureAwait(false);
            } catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException) {
                ConsoleLogger.Default.WriteLineError($"Failed to read response file '{source}'. {error.Message}");
                return false;
            }
            args[index] = $"@{snapshot}";
        }
        return true;
    }

    private static async ValueTask<Summary[]> RunHostedAsync(Assembly assembly, IConfig config, BenchHost host, CancellationToken cancellationToken) {
        (bool valid, IReadOnlyList<Type> types) = BenchmarkDotNet.Running.TypeFilter.GetTypesWithRunnableBenchmarks([], [assembly], ConsoleLogger.Default);
        if (!valid)
            return [];

        BenchmarkRunInfo[] runs = await BenchmarkDotNet.Running.TypeFilter.FilterAsync(config, types, cancellationToken).ConfigureAwait(false);
        if (runs.Length is 0) {
            ConsoleLogger.Default.WriteLineError("No benchmarks match the selected filters. Use --list flat to see available cases.");
            return [];
        }
        if (runs.SelectMany(static run => run.BenchmarksCases).FirstOrDefault(static benchmark => !BenchProfile.UsesHostThread(benchmark.Job)) is { } incompatible) {
            ConsoleLogger.Default.WriteLineError(HostThreadRequired(host, incompatible.DisplayInfo));
            foreach (BenchmarkRunInfo run in runs)
                await run.DisposeAsync().ConfigureAwait(false);
            return [];
        }
        return await BenchmarkRunner.RunAsync(runs, cancellationToken).ConfigureAwait(false);
    }

    private static string HostThreadRequired(BenchHost host, string target)
        => $"{host} benchmarks require an in-process toolchain on the runner thread. Remove the runtime or toolchain override for '{target}'.";
}
