using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class IterationSampleExporter(string source, Func<BenchmarkCase, Option<CaseReading>> reading) : IExporter {
    public string Name => $"{nameof(IterationSampleExporter)}-{source}";

    public ValueTask ExportAsync(Summary summary, ILogger logger, CancellationToken cancellationToken) =>
        toSeq(summary.Reports).Choose(report => Sampled(report, logger)).Strict() switch {
            { IsEmpty: true } => ValueTask.CompletedTask,
            var sampled => WrittenAsync(
                Path.Combine(summary.ResultsDirectoryPath, $"{summary.Title}-samples-{source}.json"),
                sampled.Fold(ImmutableSortedDictionary.Create<string, SampleEntry>(StringComparer.Ordinal), static (file, entry) => file.Add(entry.Benchmark, entry.Entry)),
                logger,
                cancellationToken),
        };

    private Option<(string Benchmark, SampleEntry Entry)> Sampled(BenchmarkReport report, ILogger logger) =>
        reading(report.BenchmarkCase).Filter(static held => !held.Series.IsEmpty || !held.Host.IsEmpty).Bind(held =>
            (Benchmark: FullNameProvider.GetBenchmarkName(report.BenchmarkCase),
             Iterations: report.AllMeasurements.Count(static measurement => measurement is { IterationMode: IterationMode.Workload, IterationStage: IterationStage.Actual })) switch {
                 var (benchmark, iterations) when held.Series.Values.All(series => series.Length == iterations) => Some((benchmark, new SampleEntry(held.Series, held.Host, Error: null))),
                 var (benchmark, iterations) => Refused(logger, benchmark, string.Create(CultureInfo.InvariantCulture,
                     $"{source} series hold {string.Join(", ", held.Series.Select(static series => $"{series.Key}={series.Value.Length.ToString(CultureInfo.InvariantCulture)}"))} samples for {iterations} actual iterations")),
             });

    private static Option<(string, SampleEntry)> Refused(ILogger logger, string benchmark, string message) {
        logger.WriteLineError($"{benchmark}: {message}");
        return Some((benchmark, new SampleEntry(ImmutableSortedDictionary<string, ImmutableArray<double>>.Empty, ImmutableSortedDictionary<string, double>.Empty, message)));
    }

    private static async ValueTask WrittenAsync(string path, ImmutableSortedDictionary<string, SampleEntry> samples, ILogger logger, CancellationToken cancellationToken) {
        await using FileStream stream = File.Create(path);
        await JsonSerializer.SerializeAsync(stream, samples, ReadingJson.Default.SampleFile, cancellationToken).ConfigureAwait(false);
        logger.WriteLineInfo($"  {path}");
    }
}
