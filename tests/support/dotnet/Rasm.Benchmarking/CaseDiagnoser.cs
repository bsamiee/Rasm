using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Serialization;
using BenchmarkDotNet.Analysers;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;
using BenchmarkDotNet.Validators;

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record CaseReading {
    public ImmutableSortedDictionary<string, double> Totals { get; init; } = ImmutableSortedDictionary<string, double>.Empty;

    public ImmutableSortedDictionary<string, ImmutableArray<double>> Series { get; init; } = ImmutableSortedDictionary<string, ImmutableArray<double>>.Empty;

    public ImmutableSortedDictionary<string, double> Host { get; init; } = ImmutableSortedDictionary<string, double>.Empty;

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public ImmutableArray<int> Launches { get; init; }
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.SnakeCaseLower, RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(CaseReading))]
[JsonSerializable(typeof(ImmutableSortedDictionary<string, CaseReading>), TypeInfoPropertyName = "Samples")]
internal sealed partial class ReadingJson : JsonSerializerContext;

internal sealed class CaseDiagnoser<THandler>(Func<BenchmarkCase, string?>? configure = null) : IInProcessDiagnoser, IExporter where THandler : IInProcessDiagnoserHandler {
    private readonly Dictionary<BenchmarkCase, CaseReading> _readings = [];

    public string Name => typeof(THandler).Name;

    public IEnumerable<string> Ids => [Name];

    public IEnumerable<IExporter> Exporters => [this];

    public IEnumerable<IAnalyser> Analysers => [];

    public RunMode GetRunMode(BenchmarkCase benchmarkCase) => RunMode.NoOverhead;

    public InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) => new(typeof(THandler), configure?.Invoke(benchmarkCase));

    public ValueTask HandleAsync(HostSignal signal, DiagnoserActionParameters parameters, CancellationToken cancellationToken) => default;

    public void DeserializeResults(BenchmarkCase benchmarkCase, string serializedResults)
        => _readings[benchmarkCase] = JsonSerializer.Deserialize(serializedResults, ReadingJson.Default.CaseReading) ?? new();

    public IEnumerable<Metric> ProcessResults(DiagnoserResults results)
        => _readings.GetValueOrDefault(results.BenchmarkCase) is { Totals: var totals }
            ? MemoryMetric.Footprints.Join(totals, static metric => metric.Id, static total => total.Key, static (metric, total) => new Metric(metric, total.Value), StringComparer.Ordinal)
            : [];

    public void DisplayResults(ILogger logger) { }

    public IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => AsyncEnumerable.Empty<BenchmarkDotNet.Validators.ValidationError>();

    public async ValueTask ExportAsync(Summary summary, ILogger logger, CancellationToken cancellationToken) {
        ImmutableSortedDictionary<string, CaseReading> samples = summary.Reports
            .Join(_readings, static report => report.BenchmarkCase, static held => held.Key, static (report, held) => (
                Name: FullNameProvider.GetBenchmarkName(held.Key),
                Reading: held.Value with {
                    Launches = report.ExecuteResults.Count > 1
                        ? [.. report.ExecuteResults.Select(static launch => launch.Measurements.Count(static row =>
                            row is { IterationMode: IterationMode.Workload, IterationStage: IterationStage.Actual }))]
                        : default,
                }))
            .ToImmutableSortedDictionary(static row => row.Name, static row => row.Reading, StringComparer.Ordinal);
        string path = Path.Join(summary.ResultsDirectoryPath, $"{summary.Title}-samples-{Name}.json");
        await File.WriteAllBytesAsync(path, JsonSerializer.SerializeToUtf8Bytes(samples, ReadingJson.Default.Samples), cancellationToken).ConfigureAwait(false);
        logger.WriteLineInfo($"  {path}");
    }
}
