using BenchmarkDotNet.Configs;
using BenchmarkDotNet.ConsoleArguments;
using BenchmarkDotNet.ConsoleArguments.ListBenchmarks;
using BenchmarkDotNet.Exporters.Json;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;

namespace Rasm.Imaging.Benchmarks;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Program {
    public static int Main(string[] args) {
        BenchmarkSwitcher switcher = BenchmarkSwitcher.FromAssembly(typeof(Program).Assembly);
        string directory = Environment.GetEnvironmentVariable("ARTIFACTS_DIR") is { Length: > 0 } artifacts
            ? Path.Combine(artifacts, "dotnet", "bench", AppDomain.CurrentDomain.FriendlyName)
            : Path.Combine(AppContext.BaseDirectory, "bench");
        IConfig config = DefaultConfig.Instance
            .WithArtifactsPath(directory)
            .WithOption(ConfigOptions.DontOverwriteResults, value: true)
            .AddExporter(JsonExporter.Full);
        Summary[] summaries = [.. args.Length is 0
            ? switcher.RunAll(config, cancellationToken: CancellationToken.None)
            : switcher.Run(args, config, CancellationToken.None)];
        bool complete = summaries.Length is 0
            ? ConfigParser.Parse(args, NullLogger.Instance, config) is (true, _, { PrintInformation: true } or { ListBenchmarkCaseMode: not ListBenchmarkCaseMode.Disabled })
            : summaries.All(static summary =>
                !summary.HasCriticalValidationErrors && !summary.Reports.IsEmpty &&
                summary.Reports.All(static report => report is { Success: true, ResultStatistics: not null }));
        return complete ? 0 : 1;
    }
}
