using System.Reflection;
using BenchmarkDotNet.Configs;
using BenchmarkDotNet.ConsoleArguments;
using BenchmarkDotNet.ConsoleArguments.ListBenchmarks;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class BenchmarkEntry {
    public const string ProfileVariable = "BENCH_PROFILE";

    extension(CommandLineOptions options) {
        public bool Informational => options is { PrintInformation: true } or { ListBenchmarkCaseMode: not ListBenchmarkCaseMode.Disabled };

        private bool Filtered => options.Filters.Any() || options.AttributeNames.Any() || options.AllCategories.Any() || options.AnyCategories.Any() || options.AnyJobCategories.Any();
    }

    public static async Task<int> RunAsync(Assembly assembly, string[] args, BenchHost host) {
        using CancellationTokenSource interruption = new();
        ConsoleCancelEventHandler onInterrupt = (_, request) => {
            request.Cancel = !interruption.IsCancellationRequested;
            interruption.Cancel();
        };
        Console.CancelKeyPress += onInterrupt;
        try {
            return await RunAsync(assembly, args, Configured(host, ResolveArtifactsPath(assembly)), interruption.Token).ConfigureAwait(false);
        } catch (OperationCanceledException) when (interruption.IsCancellationRequested) {
            return 130;
        } finally {
            Console.CancelKeyPress -= onInterrupt;
        }
    }

    public static async Task<int> RunAsync(Assembly assembly, string[] args, IConfig config, CancellationToken cancellationToken = default) {
        BenchmarkSwitcher switcher = BenchmarkSwitcher.FromAssembly(assembly);
        (bool parsed, _, CommandLineOptions? options) = ParseArguments(args);
        bool informational = options?.Informational ?? false;
        Summary[] summaries = [.. parsed && options is not null && !informational && !options.Filtered
            ? await switcher.RunAllAsync(config, args, cancellationToken).ConfigureAwait(false)
            : await switcher.RunAsync(args, config, cancellationToken).ConfigureAwait(false)];
        return (parsed, informational, summaries) switch {
            (true, true, _) => 0,
            (true, false, [_, ..]) when summaries.All(static summary =>
                !summary.HasCriticalValidationErrors && !summary.Reports.IsEmpty &&
                summary.Reports.All(static report => report is { Success: true, ResultStatistics: not null })) => 0,
            _ => 1,
        };
    }

    public static ManualConfig Configured(BenchHost host, string artifactsPath) =>
        Optional(Environment.GetEnvironmentVariable(ProfileVariable)).Map(static name => name.Trim()).Filter(static name => name.Length > 0).Match(
            Some: static name => BenchProfile.TryGet(name, out BenchProfile? found)
                ? found
                : throw new ArgumentException($"Unknown benchmark profile '{name}'. Expected one of: {string.Join(", ", BenchProfile.Items.Select(static item => item.Key))}.", nameof(name)),
            None: static () => BenchProfile.Default).Create(host, artifactsPath);

    public static (bool IsSuccess, IConfig? Config, CommandLineOptions? Options) ParseArguments(string[] args) =>
        ConfigParser.Parse(args, NullLogger.Instance, DefaultConfig.Instance);

    public static string ResolveArtifactsPath(Assembly assembly, string? launchDirectory = null) =>
        (Environment.GetEnvironmentVariable("ARTIFACTS_DIR"), assembly.GetName().Name ?? AppDomain.CurrentDomain.FriendlyName) switch {
            ({ Length: > 0 } artifacts, var name) => Path.Combine(Path.GetFullPath(artifacts, launchDirectory ?? Environment.CurrentDirectory), "dotnet", "bench", name),
            (_, var name) => Path.Combine(AppContext.BaseDirectory, "bench", name),
        };
}
