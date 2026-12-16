using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

internal sealed class IterationSampleExporter(string source, Func<BenchmarkCase, Option<CaseReading>> reading) : IExporter {
    public string Name => $"{nameof(IterationSampleExporter)}-{source}";

    public async ValueTask ExportAsync(Summary summary, ILogger logger, CancellationToken cancellationToken) {
        ImmutableSortedDictionary<string, SampleEntry> samples = summary.Reports
            .SelectMany(report => reading(report.BenchmarkCase).Filter(static held => !held.Series.IsEmpty || !held.Host.IsEmpty).ToSeq()
                .Map(held => (Name: FullNameProvider.GetBenchmarkName(report.BenchmarkCase), Reading: held, Iterations: report.AllMeasurements.Count(CaseReading.Measured))))
            .ToImmutableSortedDictionary(static row => row.Name, row => {
                CaseReading held = row.Reading;
                string[] mismatches = [.. held.Series.Where(series => series.Value.Length != row.Iterations)
                    .Select(static series => string.Create(CultureInfo.InvariantCulture, $"{series.Key}={series.Value.Length}"))];
                return mismatches.Length is 0
                    ? new SampleEntry(held.Series, held.Host, Error: null)
                    : new SampleEntry(ImmutableSortedDictionary<string, ImmutableArray<double>>.Empty, ImmutableSortedDictionary<string, double>.Empty,
                        string.Create(CultureInfo.InvariantCulture, $"{source} reported {string.Join(", ", mismatches)} samples for {row.Iterations} actual iterations"));
            }, StringComparer.Ordinal);

        await when(!samples.IsEmpty, IO.liftAsync(async () => {
            toSeq(samples).Iter(entry => Optional(entry.Value.Error).Iter(error => logger.WriteLineError($"{entry.Key}: {error}")));
            string path = Path.Combine(summary.ResultsDirectoryPath, $"{summary.Title}-samples-{source}.json");
            await using FileStream stream = File.Create(path);
            await JsonSerializer.SerializeAsync(stream, samples, ReadingJson.Default.SampleFile, cancellationToken).ConfigureAwait(false);
            logger.WriteLineInfo($"  {path}");
            return unit;
        })).As().RunAsync(cancellationToken).ConfigureAwait(false);
    }
}
