using System.Collections.Generic;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading.Channels;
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
using BenchmarkDotNet.Toolchains.InProcess.NoEmit;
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

    public static readonly BenchProfile Proxy = new(nameof(Proxy), ProxyJobs);
    public static readonly BenchProfile Analysis = new(nameof(Analysis), AnalysisJobs);
    public static readonly BenchProfile Simd = new(nameof(Simd), static (host, artifactsPath) => (host, RuntimeInformation.ProcessArchitecture) switch {
        (not BenchHost.Headless, _) => throw new NotSupportedException("SIMD ablation requires a launched process that can read the DOTNET_Enable variables."),
        (_, Architecture.Arm64) => Ablated(artifactsPath, "NoAdvSimd", "DOTNET_EnableAdvSimd"),
        (_, Architecture.X64) => Ablated(artifactsPath, "NoAvx2", "DOTNET_EnableAvx2"),
        (_, var architecture) => throw new PlatformNotSupportedException($"SIMD ablation names no instruction set for {architecture}."),
    });
    public static readonly BenchProfile Trace = new(nameof(Trace), TraceJobs);

    [UseDelegateFromConstructor]
    public partial ManualConfig Create(BenchHost host, string artifactsPath);

    internal static bool UsesHostThread(Job job)
        => job.Infrastructure.Toolchain is { } toolchain
            && (SameThreadInProcess.Equals(toolchain) || SameThreadNoEmit.Equals(toolchain));

    private static ManualConfig ProxyJobs(BenchHost host, string artifactsPath)
        => Base(artifactsPath, Hosted(Short.WithId(nameof(Proxy)), host).AsDefault()).AddDiagnoser(MemoryDiagnoser.Default);

    private static ManualConfig AnalysisJobs(BenchHost host, string artifactsPath)
        => host is BenchHost.Rhino
            ? throw new NotSupportedException("Disassembly reads a process RhinoBenchHost shares with Rhino, so Rhino suites take no analysis profile.")
            : Base(artifactsPath, Hosted(Short.WithId(nameof(Analysis)), host).AsDefault())
                .AddDiagnoser(MemoryDiagnoser.Default, new DisassemblyDiagnoser(new DisassemblyDiagnoserConfig(maxDepth: 3, printSource: true)));

    private static ManualConfig TraceJobs(BenchHost host, string artifactsPath)
        => Base(artifactsPath, Hosted(Short.WithEngineFactory(Iterations).WithId(nameof(Trace)), host).AsDefault())
            .AddDiagnoser(new RuntimeProfiler(EventPipeProfile.CpuSampling), new RuntimeCollector(), MemoryDiagnoser.Default);

    private static Job Hosted(Job job, BenchHost host)
        => host switch {
            BenchHost.Headless => job,
            BenchHost.Metal or BenchHost.Rhino => job.WithToolchain(SameThreadInProcess).WithEngineFactory(job.Infrastructure.EngineFactory ?? Iterations),
        };

    private static ManualConfig Ablated(string artifactsPath, string id, string variable) {
        Job measured = (OperatingSystem.IsMacOS() ? Measured.WithEngineFactory(MeasuredEngine) : Measured).WithWarmupCount(0);
        return Base(artifactsPath,
            measured.WithId("BaselineSimd").AsBaseline(),
            measured.WithId(id).WithEnvironmentVariable(variable, "0"),
            measured.WithId("Scalar").WithEnvironmentVariable("DOTNET_EnableHWIntrinsic", "0"))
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
            .AddValidator(jobs.Any(static job => job.Infrastructure.Toolchain is { IsInProcess: true }) ? [InProcessValidator.FailOnError] : []);
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class BenchmarkCases(BenchHost host) : IValidator {
    public bool TreatsWarningsAsErrors => true;

    internal static string HostThreadRequired(BenchHost host, string target)
        => $"{host} benchmarks require an in-process toolchain on the runner thread. Remove the runtime or toolchain override for '{target}'.";

    public IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => validationParameters.Benchmarks
            .GroupBy(static benchmark => (benchmark.Descriptor, Job: benchmark.Job.ResolvedId))
            .SelectMany(group => {
                string method = group.Key.Descriptor.DisplayInfo;
                string?[] issues = [
                    group.Key.Descriptor.Categories.Length is 0 ? $"Benchmark '{method}' must declare a category." : null,
                    host is not BenchHost.Headless && group.FirstOrDefault(static benchmark => !BenchProfile.UsesHostThread(benchmark.Job)) is { } incompatible
                        ? HostThreadRequired(host, incompatible.DisplayInfo) : null,
                ];
                return issues.OfType<string>().Select(issue => new BenchmarkDotNet.Validators.ValidationError(isCritical: true, issue, group.First()))
                    .Concat(group.GroupBy(static benchmark => benchmark.Parameters.DisplayInfo, StringComparer.Ordinal)
                        .Where(static cases => cases.Skip(1).Any())
                        .Select(cases => new BenchmarkDotNet.Validators.ValidationError(isCritical: true,
                            $"Duplicate benchmark arguments '{cases.Key}' on '{method}' for job '{group.Key.Job}'.", cases.First())));
            }).ToAsyncEnumerable();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class BenchmarkEntry {
    public static async Task<int> RunConsoleAsync(Assembly assembly, string[] args, BenchHost host, string? launchDirectory = null,
        IFilter? filter = null, Func<IO<int>, IO<int>>? session = null) {
        using CancellationTokenSource cancellation = new();
        Channel<Unit> interrupts = Channel.CreateBounded<Unit>(1);
        ConsoleCancelEventHandler interrupt = (_, signal) => {
            signal.Cancel = true;
            _ = interrupts.Writer.TryWrite(unit);
        };
        Task forwarding = ForwardCancellationAsync();
        Console.CancelKeyPress += interrupt;
        try {
            return await RunAsync(assembly, args, host, cancellation.Token, launchDirectory, filter, session).ConfigureAwait(false);
        } finally {
            Console.CancelKeyPress -= interrupt;
            _ = interrupts.Writer.TryComplete();
            await forwarding.ConfigureAwait(false);
        }

        async Task ForwardCancellationAsync() {
            try {
                bool requested = await interrupts.Reader.WaitToReadAsync(CancellationToken.None).ConfigureAwait(false);
                await (requested ? cancellation.CancelAsync() : Task.CompletedTask).ConfigureAwait(false);
            } catch (AggregateException error) {
                Console.Error.WriteLine(error);
            }
        }
    }

    public static Task<int> RunAsync(Assembly assembly, string[] args, BenchHost host, CancellationToken cancellationToken, string? launchDirectory = null,
        IFilter? filter = null, Func<IO<int>, IO<int>>? session = null)
        => cancellationToken.IsCancellationRequested ? Task.FromResult(130) : RunConfiguredAsync(assembly, args, host, launchDirectory, filter, session, cancellationToken);

    private static async Task<int> RunConfiguredAsync(Assembly assembly, string[] args, BenchHost host, string? launchDirectory,
        IFilter? filter, Func<IO<int>, IO<int>>? session, CancellationToken cancellationToken) {
        string name = assembly.GetName().Name ?? AppDomain.CurrentDomain.FriendlyName;
        string path = Environment.GetEnvironmentVariable("ARTIFACTS_DIR") switch {
            { Length: > 0 } artifacts => Path.Combine(Path.GetFullPath(artifacts, launchDirectory ?? Environment.CurrentDirectory), "dotnet", "bench", name),
            _ => Path.Combine(AppContext.BaseDirectory, "bench", name),
        };
        BenchProfile profile = ParseProfile(Environment.GetEnvironmentVariable("BENCH_PROFILE")?.Trim());
        ManualConfig config = profile.Create(host, path).AddValidator(new BenchmarkCases(host));
        _ = Optional(filter).Iter(selected => config.AddFilter(selected));
        try {
            await using RuntimeProfiler? runtime = config.GetDiagnosers().OfType<RuntimeProfiler>().SingleOrDefault();
            int result = await DispatchAsync().ConfigureAwait(false);
            return cancellationToken.IsCancellationRequested ? 130 : result;
        } catch (OperationCanceledException interrupted) when (cancellationToken.IsCancellationRequested || interrupted.CancellationToken.IsCancellationRequested) {
            return 130;
        }

        static BenchProfile ParseProfile(string? value)
            => value switch {
                null or "" => BenchProfile.Default,
                _ when BenchProfile.TryGet(value, out BenchProfile? found) => found,
                _ => throw new ArgumentException($"Unknown benchmark profile '{value}'. Expected one of {string.Join(", ", BenchProfile.Items.Select(static item => item.Key))}.", nameof(value)),
            };

        async ValueTask<int> DispatchAsync() {
            LogCapture diagnostics = new();
            (bool parsed, IConfig? commandLine, CommandLineOptions? options) = ConfigParser.Parse(args, diagnostics, config);
            cancellationToken.ThrowIfCancellationRequested();
            return (parsed, commandLine, options) switch {
                (true, not null, { PrintInformation: true } or { ListBenchmarkCaseMode: not ListBenchmarkCaseMode.Disabled })
                    => await DescribeAsync().ConfigureAwait(false),
                (true, { } command, not null) when host is not BenchHost.Headless
                    && ManualConfig.Union(config, command).GetJobs().FirstOrDefault(static job => !BenchProfile.UsesHostThread(job)) is { } incompatible
                    => Refuse(BenchmarkCases.HostThreadRequired(host, incompatible.ResolvedId)),
                (true, not null, { ApplesToApples: true }) when host is not BenchHost.Headless
                    => Refuse("Apples-to-apples comparison requires multiple jobs. Use a headless suite for that comparison."),
                (true, not null, not null) => await MeasureAsync().ConfigureAwait(false),
                _ => Refuse(reason: null),
            };

            int Refuse(string? reason) {
                _ = toSeq(diagnostics.CapturedOutput).Iter(static line => ConsoleLogger.Default.Write(line.Kind, line.Text));
                _ = Optional(reason).Iter(ConsoleLogger.Default.WriteLineError);
                return 1;
            }
        }

        async ValueTask<int> DescribeAsync() {
            _ = await BenchmarkRunner.RunAsync(assembly, config, args, cancellationToken).ConfigureAwait(false);
            return 0;
        }

        async ValueTask<int> MeasureAsync() {
            using MetalGpuCollector? gpu = host is BenchHost.Metal && profile == BenchProfile.Default ? new() : null;
            _ = Optional(gpu).Iter(collector => config.AddDiagnoser(collector));
            return session is null ? await RunCasesAsync(cancellationToken).ConfigureAwait(false) : await RunSessionAsync(session).ConfigureAwait(false);
        }

        async Task<int> RunCasesAsync(CancellationToken token) {
            token.ThrowIfCancellationRequested();
            Summary[] summaries = await BenchmarkRunner.RunAsync(assembly, config, args, token).ConfigureAwait(false);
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
    }
}
