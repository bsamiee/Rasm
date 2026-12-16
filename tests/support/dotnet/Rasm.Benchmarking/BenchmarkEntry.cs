using System.Reflection;
using BenchmarkDotNet.Configs;
using BenchmarkDotNet.ConsoleArguments;
using BenchmarkDotNet.ConsoleArguments.ListBenchmarks;
using BenchmarkDotNet.Filters;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

public static class BenchmarkEntry {
    extension(CommandLineOptions options) {
        private bool Informational => options is { PrintInformation: true } or { ListBenchmarkCaseMode: not ListBenchmarkCaseMode.Disabled };

        private bool Filtered
            => options.Filters.Any() || options.AttributeNames.Any() || options.AllCategories.Any() || options.AnyCategories.Any() || options.AnyJobCategories.Any();
    }

    public static async Task<int> RunAsync(Assembly assembly, string[] args, BenchHost host, string? launchDirectory = null,
        IFilter? filter = null, Func<IO<int>, IO<int>>? session = null) {
        string name = assembly.GetName().Name ?? AppDomain.CurrentDomain.FriendlyName;
        string path = Environment.GetEnvironmentVariable("ARTIFACTS_DIR") switch {
            { Length: > 0 } artifacts => Path.Combine(Path.GetFullPath(artifacts, launchDirectory ?? Environment.CurrentDirectory), "dotnet", "bench", name),
            _ => Path.Combine(AppContext.BaseDirectory, "bench", name),
        };
        ManualConfig config = Profile.Create(host, path);
        _ = Optional(filter).Iter(selected => config.AddFilter(selected));
        (bool parsed, _, CommandLineOptions? options) = ConfigParser.Parse(args, NullLogger.Instance, config);
        BenchmarkSwitcher switcher = BenchmarkSwitcher.FromAssembly(assembly);

        async Task<int> RunCasesAsync(CancellationToken token) {
            Summary[] summaries = [.. options is not null && !options.Filtered
                ? await switcher.RunAllAsync(config, args, token).ConfigureAwait(false)
                : await switcher.RunAsync(args, config, token).ConfigureAwait(false)];
            return summaries.Length > 0 && summaries.All(static summary =>
                !summary.HasCriticalValidationErrors && !summary.Reports.IsEmpty &&
                summary.Reports.All(static report => report is { Success: true, ResultStatistics: not null })) ? 0 : 1;
        }

        try {
            return session switch {
                _ when !parsed || options is null || options.Informational =>
                    ignore(await switcher.RunAsync(args, config, CancellationToken.None).ConfigureAwait(false)).Return(parsed && options is not null ? 0 : 1),
                null => await RunCasesAsync(CancellationToken.None).ConfigureAwait(false),
                { } hosted => await hosted(IO.liftAsync(environment => RunCasesAsync(environment.Token))).RunAsync(CancellationToken.None).ConfigureAwait(false),
            };
        } catch (OperationCanceledException interrupted) when (interrupted.CancellationToken.IsCancellationRequested) {
            return 130;
        }
    }

    private static BenchProfile Profile
        => Optional(Environment.GetEnvironmentVariable("BENCH_PROFILE")).Map(static name => name.Trim()).Filter(static name => name.Length > 0).Match(
            Some: static name => BenchProfile.TryGet(name, out BenchProfile? found)
                ? found
                : throw new ArgumentException($"Unknown benchmark profile '{name}'. Expected one of: {string.Join(", ", BenchProfile.Items.Select(static item => item.Key))}.", nameof(name)),
            None: static () => BenchProfile.Default);
}
