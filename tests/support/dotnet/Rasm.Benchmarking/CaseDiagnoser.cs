using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Text.Json;
using BenchmarkDotNet.Analysers;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;
using BenchmarkDotNet.Validators;

namespace Rasm.Benchmarking;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class CaseDiagnoser(string id) : IInProcessDiagnoser {
    private readonly ConcurrentDictionary<BenchmarkCase, CaseReading> _readings = [];

    // --- [IDIAGNOSER]

    public IEnumerable<string> Ids => [id];

    public IEnumerable<IExporter> Exporters => field ??= [new IterationSampleExporter(id, benchmarkCase => Optional(_readings.GetValueOrDefault(benchmarkCase)))];

    public IEnumerable<IAnalyser> Analysers => [];

    public RunMode GetRunMode(BenchmarkCase benchmarkCase) => RunMode.NoOverhead;

    public ValueTask HandleAsync(HostSignal signal, DiagnoserActionParameters parameters, CancellationToken cancellationToken) => default;

    public IEnumerable<Metric> ProcessResults(DiagnoserResults results) => Optional(_readings.GetValueOrDefault(results.BenchmarkCase)).Map(Metrics).IfNone([]);

    public void DisplayResults(ILogger logger) { }

    public IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => validationParameters.Benchmarks
            .GroupBy(static benchmark => FullNameProvider.GetBenchmarkName(benchmark), StringComparer.Ordinal)
            .Where(static cases => cases.Skip(1).Any())
            .Select(cases => new BenchmarkDotNet.Validators.ValidationError(isCritical: true, $"{id} keys samples by full name, and {cases.Key} runs under {cases.Count()} jobs.", cases.First()))
            .ToAsyncEnumerable();

    // --- [IN_PROCESS]

    public abstract InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase);

    public void DeserializeResults(BenchmarkCase benchmarkCase, string serializedResults)
        => _ = _readings.AddOrUpdate(benchmarkCase, static (_, launch) => new CaseReading().Merged(launch), static (_, held, launch) => held.Merged(launch),
            JsonSerializer.Deserialize(serializedResults, ReadingJson.Default.CaseReading) ?? throw new InvalidDataException($"Diagnoser handler sent no reading: '{serializedResults}'."));

    private protected virtual IEnumerable<Metric> Metrics(CaseReading reading) => [];
}
