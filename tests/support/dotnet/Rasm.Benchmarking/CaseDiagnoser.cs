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

public abstract class CaseDiagnoser : IInProcessDiagnoser {
    private string Id => GetType().Name;
    private readonly ConcurrentDictionary<BenchmarkCase, CaseReading> _readings = [];

    public IEnumerable<string> Ids => [Id];

    public virtual IEnumerable<IExporter> Exporters => field ??= [new IterationSampleExporter(Id, benchmarkCase => Optional(_readings.GetValueOrDefault(benchmarkCase)))];

    public IEnumerable<IAnalyser> Analysers => [];

    public RunMode GetRunMode(BenchmarkCase benchmarkCase) => RunMode.NoOverhead;

    public ValueTask HandleAsync(HostSignal signal, DiagnoserActionParameters parameters, CancellationToken cancellationToken) => default;

    public IEnumerable<Metric> ProcessResults(DiagnoserResults results) => Optional(_readings.GetValueOrDefault(results.BenchmarkCase)).Map(Metrics).IfNone([]);

    public void DisplayResults(ILogger logger) { }

    public virtual IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => validationParameters.Benchmarks
            .GroupBy(static benchmark => FullNameProvider.GetBenchmarkName(benchmark), StringComparer.Ordinal)
            .Where(static cases => cases.Skip(1).Any())
            .Select(cases => new BenchmarkDotNet.Validators.ValidationError(isCritical: true, $"{Id} keys samples by full name, and {cases.Key} runs under {cases.Count()} jobs.", cases.First()))
            .ToAsyncEnumerable();

    public abstract InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase);

    public virtual void DeserializeResults(BenchmarkCase benchmarkCase, string serializedResults)
        => _ = _readings.AddOrUpdate(benchmarkCase, static (_, launch) => launch, static (_, held, launch) => held.Merged(launch),
            JsonSerializer.Deserialize(serializedResults, ReadingJson.Default.CaseReading) ?? throw new InvalidDataException($"Diagnoser handler sent no reading: '{serializedResults}'."));

    private protected virtual IEnumerable<Metric> Metrics(CaseReading reading) => [];
}
