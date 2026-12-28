using System.Collections.Generic;
using System.Diagnostics.Tracing;
using System.Text.Json;
using BenchmarkDotNet.Analysers;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;
using BenchmarkDotNet.Validators;
using Microsoft.Diagnostics.NETCore.Client;
using Microsoft.Diagnostics.Tracing;
using Microsoft.Diagnostics.Tracing.Parsers;
using Microsoft.Diagnostics.Tracing.Parsers.Clr;

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class AllocationProfiler(EventPipeProfile profile) : IDiagnoser {
    private readonly EventPipeProfiler _pipe = new(profile, [
        new EventPipeProvider(ClrTraceEventParser.ProviderName, EventLevel.Informational, (long)(ClrTraceEventParser.Keywords.AllocationSampling
            | (profile is EventPipeProfile.CpuSampling ? ClrTraceEventParser.Keywords.Default : ClrTraceEventParser.Keywords.None))),
    ]);

    public IEnumerable<string> Ids => [nameof(AllocationProfiler)];

    public IEnumerable<IExporter> Exporters => [];

    public IEnumerable<IAnalyser> Analysers => [];

    public RunMode GetRunMode(BenchmarkCase benchmarkCase) => _pipe.GetRunMode(benchmarkCase);

    public ValueTask HandleAsync(HostSignal signal, DiagnoserActionParameters parameters, CancellationToken cancellationToken) => _pipe.HandleAsync(signal, parameters, cancellationToken);

    public IEnumerable<Metric> ProcessResults(DiagnoserResults results) {
        string trace = Directory.EnumerateFiles(results.BenchmarkCase.Config.ArtifactsPath, "*.nettrace").MaxBy(File.GetLastWriteTimeUtc)
            ?? throw new InvalidDataException($"EventPipe wrote no trace for {FullNameProvider.GetBenchmarkName(results.BenchmarkCase)}.");
        IEnumerable<Metric> exported = profile is EventPipeProfile.CpuSampling ? _pipe.ProcessResults(results) : [];
        (double count, CaseReading types) = AllocationReader.Read(trace);
        File.WriteAllText(Path.ChangeExtension(trace, "runtime.json"), JsonSerializer.Serialize(types, ReadingJson.Default.CaseReading));
        return [.. exported, new Metric(MemoryMetric.Allocations, count)];
    }

    public void DisplayResults(ILogger logger) => _pipe.DisplayResults(logger);

    public IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters) => _pipe.ValidateAsync(validationParameters);
}

file sealed class AllocationReader {
    private const double SamplingMeanBytes = 100d * 1_024d;

    private bool _measuring;
    private long _operations;
    private ImmutableSortedDictionary<string, (double Count, double Bytes)> _types = ImmutableSortedDictionary.Create<string, (double Count, double Bytes)>(StringComparer.Ordinal);

    internal static (double Count, CaseReading Types) Read(string trace) {
        AllocationReader reader = new();
        using EventPipeEventSource source = new(trace);
        source.Dynamic.All += reader.Crossed;
        source.Clr.AllocationSampling += reader.Sampled;
        return source.Process() && source.EventsLost is 0
            ? (reader._types.Values.Sum(static type => type.Count) / reader._operations, new CaseReading {
                Totals = reader._types
                    .SelectMany(static type => new (string Metric, double Value)[] { ($"alloc_count/{type.Key}", type.Value.Count), ($"alloc_bytes/{type.Key}", type.Value.Bytes) })
                    .ToImmutableSortedDictionary(static total => total.Metric, total => total.Value / reader._operations, StringComparer.Ordinal),
            })
            : throw new InvalidDataException($"The trace {trace} ends early or lost events, so its allocations are undercounted.");
    }

    private void Crossed(TraceEvent data)
        => (_measuring, _operations) = (data.ProviderName, (int)data.ID) switch {
            (EngineEventSource.SourceName, EngineEventSource.WorkloadActualStartEventId) => (true, _operations),
            (EngineEventSource.SourceName, EngineEventSource.WorkloadActualStopEventId) => (false, _operations + (long)data.PayloadValue(0)),
            _ => (_measuring, _operations),
        };

    private void Sampled(AllocationSampledTraceData sample) {
        double allocations = 0.5d + 0.5d / double.Tanh(sample.ObjectSize / (2d * SamplingMeanBytes));
        (double count, double bytes) = _types.GetValueOrDefault(sample.TypeName);
        _types = _measuring ? _types.SetItem(sample.TypeName, (count + allocations, bytes + allocations * sample.ObjectSize)) : _types;
    }
}
