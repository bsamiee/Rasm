using System.Collections.Generic;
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
using ValidationError = BenchmarkDotNet.Validators.ValidationError;

namespace Rasm.Benchmarks.Harness;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
public sealed partial class BenchProfile {
    public static readonly BenchProfile Headless = new("headless", BenchmarkConfigs.Headless);
    public static readonly BenchProfile MetalInProcess = new("metal", BenchmarkConfigs.MetalInProcess);
    public static readonly BenchProfile RhinoMainThread = new("rhino", BenchmarkConfigs.RhinoMainThread);
    public static readonly BenchProfile Proxy = new("proxy", BenchmarkConfigs.Proxy);
    public static readonly BenchProfile Analysis = new("analysis", BenchmarkConfigs.Analysis);
    public static readonly BenchProfile SimdAblation = new("simd", BenchmarkConfigs.SimdAblation);
    public static readonly BenchProfile Smoke = new("smoke", BenchmarkConfigs.Smoke);

    [UseDelegateFromConstructor]
    public partial IConfig Create(string artifactsPath);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class MandatoryCategoryValidator : IValidator {
    public static MandatoryCategoryValidator FailOnError { get; } = new(treatsWarningsAsErrors: true);

    private MandatoryCategoryValidator(bool treatsWarningsAsErrors) => TreatsWarningsAsErrors = treatsWarningsAsErrors;

    public bool TreatsWarningsAsErrors { get; }

    public IAsyncEnumerable<ValidationError> ValidateAsync(ValidationParameters validationParameters) =>
        validationParameters.Benchmarks
            .Where(static benchmark => benchmark.Descriptor.Categories.Length is 0)
            .Select(benchmark => new ValidationError(TreatsWarningsAsErrors, $"Benchmark '{benchmark.Descriptor.DisplayInfo}' must declare at least one [BenchmarkCategory].", benchmark))
            .ToAsyncEnumerable();
}

public sealed class UniqueArgumentsValidator : IValidator {
    public static UniqueArgumentsValidator FailOnError { get; } = new(treatsWarningsAsErrors: true);

    private UniqueArgumentsValidator(bool treatsWarningsAsErrors) => TreatsWarningsAsErrors = treatsWarningsAsErrors;

    public bool TreatsWarningsAsErrors { get; }

    public IAsyncEnumerable<ValidationError> ValidateAsync(ValidationParameters validationParameters) =>
        validationParameters.Benchmarks
            .GroupBy(static benchmark => (benchmark.Descriptor.DisplayInfo, benchmark.Job.ResolvedId, benchmark.Parameters.DisplayInfo))
            .Where(static group => group.Skip(1).Any())
            .Select(group => new ValidationError(TreatsWarningsAsErrors, $"Duplicate benchmark argument combination '{group.Key.Item3}' on '{group.Key.Item1}'.", group.First()))
            .ToAsyncEnumerable();
}

public sealed class TooManyTestCasesValidator : IValidator {
    private const int Limit = 16;

    public static TooManyTestCasesValidator FailOnError { get; } = new();

    private TooManyTestCasesValidator() { }

    public bool TreatsWarningsAsErrors => true;

    public IAsyncEnumerable<ValidationError> ValidateAsync(ValidationParameters validationParameters) =>
        validationParameters.Benchmarks
            .GroupBy(static benchmark => (benchmark.Descriptor, benchmark.Job))
            .Where(static group => group.Skip(Limit).Any())
            .Select(static group => new ValidationError(isCritical: true, $"Benchmark '{group.Key.Descriptor.DisplayInfo}' has {group.Count()} argument combinations for job '{group.Key.Job.ResolvedId}'; limit is {Limit}.", group.First()))
            .ToAsyncEnumerable();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class BenchmarkConfigs {

    // --- [CONSTANTS]

    private const int DefaultMinIterations = 15;
    private const int DefaultMaxIterations = 20;
    private const int DefaultIterationMilliseconds = 250;
    private const int ProxyWarmupCount = 1;
    private const int ProxyIterationCount = 5;

    public static IToolchain SameThreadInProcess { get; } =
        InProcessEmitToolchain.From(new InProcessEmitSettings { ExecuteOnSeparateThread = false });

    private static Job CanonicalJob { get; } = Job.Default
        .WithJitTieringMode(JitTieringMode.Force)
        .WithWarmupCount(0)
        .WithIterationTime(TimeInterval.FromMilliseconds(DefaultIterationMilliseconds))
        .WithMinIterationCount(DefaultMinIterations)
        .WithMaxIterationCount(DefaultMaxIterations)
        .DontEnforcePowerPlan();

    // --- [PROFILES]

    public static IConfig Headless(string artifactsPath) =>
        Diagnosed(artifactsPath).AddJob(CanonicalJob.AsDefault());

    public static IConfig MetalInProcess(string artifactsPath) =>
        Diagnosed(artifactsPath)
            .AddJob(CanonicalJob.WithToolchain(SameThreadInProcess).AsDefault())
            .AddDiagnoser(MetalGpuDiagnoser.Default)
            .AddValidator(InProcessValidator.FailOnError);

    public static ManualConfig RhinoMainThread(string artifactsPath) => RhinoMainThread(artifactsPath, CanonicalJob);

    public static ManualConfig RhinoMainThread(string artifactsPath, Job job) =>
        Diagnosed(artifactsPath)
            .AddJob(job.WithToolchain(SameThreadInProcess).AsDefault())
            .AddValidator(InProcessValidator.FailOnError);

    public static IConfig Proxy(string artifactsPath) =>
        Base(artifactsPath)
            .AddJob(Job.ShortRun
                .WithId("Proxy")
                .WithJitTieringMode(JitTieringMode.Force)
                .WithWarmupCount(ProxyWarmupCount)
                .WithIterationCount(ProxyIterationCount)
                .DontEnforcePowerPlan()
                .AsDefault())
            .AddDiagnoser(MemoryDiagnoser.Default);

    public static IConfig Analysis(string artifactsPath) =>
        Base(artifactsPath)
            .AddJob(Job.ShortRun
                .WithId("Analysis")
                .WithArguments([new MsBuildArgument("/p:DebugType=portable")])
                .DontEnforcePowerPlan()
                .AsDefault())
            .AddDiagnoser(MemoryDiagnoser.Default)
            .AddDiagnoser(new DisassemblyDiagnoser(new DisassemblyDiagnoserConfig(
                maxDepth: 3,
                printSource: true,
                printInstructionAddresses: false,
                exportGithubMarkdown: true)));

    public static IConfig SimdAblation(string artifactsPath) {
        (string id, string environmentVariable) = RuntimeInformation.ProcessArchitecture switch {
            Architecture.Arm64 => ("NoAdvSimd", "DOTNET_EnableAdvSimd"),
            Architecture.X64 or Architecture.X86 => ("NoAvx2", "DOTNET_EnableAvx2"),
            _ => throw new PlatformNotSupportedException($"SIMD ablation is not configured for {RuntimeInformation.ProcessArchitecture}."),
        };
        return Base(artifactsPath)
            .AddJob(CanonicalJob.WithId("BaselineSimd").AsBaseline())
            .AddJob(CanonicalJob.WithId(id).WithEnvironmentVariable(new EnvironmentVariable(environmentVariable, "0")))
            .AddJob(CanonicalJob.WithId("Scalar").WithEnvironmentVariable(new EnvironmentVariable("DOTNET_EnableHWIntrinsic", "0")))
            .AddDiagnoser(MemoryDiagnoser.Default);
    }

    public static IConfig Smoke(string artifactsPath) =>
        Base(artifactsPath)
            .AddJob(Job.Dry.WithId("Smoke").WithToolchain(SameThreadInProcess).AsDefault())
            .AddValidator(InProcessValidator.FailOnError);

    private static ManualConfig Diagnosed(string artifactsPath) =>
        Base(artifactsPath)
            .AddDiagnoser(MemoryDiagnoser.Default)
            .AddDiagnoser(ThreadingDiagnoser.Default)
            .AddDiagnoser(ExceptionDiagnoser.Default)
            .AddDiagnoser(NativeMemoryDiagnoser.Default);

    private static ManualConfig Base(string artifactsPath) =>
        ManualConfig.Create(DefaultConfig.Instance)
            .WithArtifactsPath(artifactsPath)
            .WithOption(ConfigOptions.DontOverwriteResults, value: true)
            .AddColumn(StatisticColumn.Median, StatisticColumn.P90, StatisticColumn.P95, StatisticColumn.StdDev)
            .AddExporter(JsonExporter.Full)
            .AddValidator(JitOptimizationsValidator.FailOnError)
            .AddValidator(DeferredExecutionValidator.FailOnError)
            .AddValidator(MandatoryCategoryValidator.FailOnError)
            .AddValidator(TooManyTestCasesValidator.FailOnError)
            .AddValidator(UniqueArgumentsValidator.FailOnError);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class BenchmarkEntry {
    public static Task<int> RunAsync(Assembly assembly, string[] args, BenchProfile defaultProfile, CancellationToken cancellationToken = default) {
        (BenchProfile profile, string[] forwarded) = ParseProfile(args, defaultProfile);
        return RunAsync(assembly, forwarded, profile.Create(ResolveArtifactsPath(assembly)), cancellationToken);
    }

    public static async Task<int> RunAsync(Assembly assembly, string[] args, IConfig config, CancellationToken cancellationToken = default) {
        BenchmarkSwitcher switcher = BenchmarkSwitcher.FromAssembly(assembly);
        (bool isSuccess, _, CommandLineOptions? options) = ParseArguments(args);
        if (!isSuccess) {
            _ = await switcher.RunAsync(args, config, cancellationToken).ConfigureAwait(false);
            return 1;
        }
        if (options is { PrintInformation: true } or { ListBenchmarkCaseMode: not ListBenchmarkCaseMode.Disabled }) {
            _ = await switcher.RunAsync(args, config, cancellationToken).ConfigureAwait(false);
            return 0;
        }
        Summary[] summaries = [.. HasFilters(options)
            ? await switcher.RunAsync(args, config, cancellationToken).ConfigureAwait(false)
            : await switcher.RunAllAsync(config, args, cancellationToken).ConfigureAwait(false)];
        return summaries.Length > 0 && summaries.All(static summary =>
            !summary.HasCriticalValidationErrors && !summary.Reports.IsEmpty &&
            summary.Reports.All(static report => report is { Success: true, ResultStatistics: not null }))
            ? 0
            : 1;
    }

    public static (bool IsSuccess, IConfig? Config, CommandLineOptions? Options) ParseArguments(string[] args) =>
        ConfigParser.Parse(args, NullLogger.Instance, DefaultConfig.Instance);

    private static (BenchProfile Profile, string[] Forwarded) ParseProfile(string[] args, BenchProfile fallback) {
        Seq<string> tokens = toSeq(args);
        (Option<string> requested, Seq<string> rest) = ExtractProfile(tokens);
        Option<string> configured = requested | Optional(Environment.GetEnvironmentVariable("BENCH_PROFILE")).Filter(static value => value.Length > 0);
        BenchProfile resolved = configured.Match(
            Some: static name => BenchProfile.TryGet(name.Trim(), out BenchProfile? found)
                ? found
                : throw new ArgumentException($"Unknown benchmark profile '{name}'. Expected one of: {string.Join(", ", BenchProfile.Items.Select(static item => item.Key))}.", nameof(name)),
            None: () => fallback);
        return (resolved, [.. rest]);
    }

    private static (Option<string> Profile, Seq<string> Forwarded) ExtractProfile(Seq<string> tokens) =>
        tokens.Fold((Profile: Option<string>.None, TakeNext: false, Remaining: Seq<string>()), static (state, token) => state.TakeNext
            ? (Some(token), false, state.Remaining)
            : token.Equals("--profile", StringComparison.OrdinalIgnoreCase)
                ? (state.Profile, true, state.Remaining)
                : token.StartsWith("--profile=", StringComparison.OrdinalIgnoreCase)
                    ? (Some(token["--profile=".Length..]), false, state.Remaining)
                    : (state.Profile, false, state.Remaining.Add(token))) switch {
                        var (profile, _, remaining) => (profile, remaining),
                    };

    public static string ResolveArtifactsPath(Assembly assembly, string? launchDirectory = null) {
        string name = assembly.GetName().Name ?? AppDomain.CurrentDomain.FriendlyName;
        return Environment.GetEnvironmentVariable("ARTIFACTS_DIR") is { Length: > 0 } artifacts
            ? Path.Combine(Path.GetFullPath(artifacts, launchDirectory ?? Environment.CurrentDirectory), "dotnet", "bench", name)
            : Path.Combine(AppContext.BaseDirectory, "bench", name);
    }

    private static bool HasFilters(CommandLineOptions? options) =>
        options is not null && (options.Filters.Any() || options.AttributeNames.Any() || options.AllCategories.Any() || options.AnyCategories.Any() || options.AnyJobCategories.Any());
}
