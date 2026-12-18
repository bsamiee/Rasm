using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics.Tracing;
using System.Runtime;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;
using Microsoft.Diagnostics.Tracing;
using Microsoft.Diagnostics.Tracing.Parsers;
using Microsoft.Diagnostics.Tracing.Parsers.Clr;

namespace Rasm.Benchmarking;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RuntimeCollector() : CaseDiagnoser("RuntimeDiagnoser") {
    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) => new(typeof(RuntimeHandler), serializedConfig: null);
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class RuntimeHandler : IInProcessDiagnoserHandler, IDisposable {
    private readonly IterationRecorder<(TimeSpan Paused, TimeSpan Compiling, long Compilations)> _recorder = new(
        static () => (GC.GetTotalPauseDuration(), JitInfo.GetCompilationTime(), JitInfo.GetCompiledMethodCount()),
        static (windows, _) => ValueTask.FromResult(new CaseReading()
            .Sampled("gc_pause_ns", windows.Map(static window => (window.Stop.Paused - window.Start.Paused).TotalNanoseconds / window.Operations))
            .Sampled("jit_ns", windows.Map(static window => (window.Stop.Compiling - window.Start.Compiling).TotalNanoseconds / window.Operations))
            .Sampled("jit_methods", windows.Map(static window => (double)(window.Stop.Compilations - window.Start.Compilations) / window.Operations))));

    public void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken)
        => _recorder.HandleAsync(signal, cancellationToken);

    public string SerializeResults() => _recorder.SerializeResults();

    public void Dispose() => _recorder.Dispose();
}

internal sealed class RuntimeProfiler(EventPipeProfile profile)
    : EventPipeProfiler(profile, [
        new(ClrTraceEventParser.ProviderName, EventLevel.Verbose, (long)(ClrTraceEventParser.Keywords.AllocationSampling | ClrTraceEventParser.Keywords.Jit
            | ClrTraceEventParser.Keywords.Type | (profile is EventPipeProfile.CpuSampling ? ClrTraceEventParser.Keywords.Default : ClrTraceEventParser.Keywords.None))),
    ]), IDiagnoser {
    private FrozenSet<string> _prior = [];

    async ValueTask IDiagnoser.HandleAsync(HostSignal signal, DiagnoserActionParameters parameters, CancellationToken cancellationToken) {
        _prior = signal switch {
            HostSignal.BeforeAnythingElse => [with(StringComparer.Ordinal), .. Traces(parameters.BenchmarkCase)],
            _ => _prior,
        };
        await HandleAsync(signal, parameters, cancellationToken).ConfigureAwait(false);
    }

    IEnumerable<Metric> IDiagnoser.ProcessResults(DiagnoserResults results) {
        string path = Traces(results.BenchmarkCase).Single(file => !_prior.Contains(file));
        (CaseReading details, double count) = TraceReader.Read(path, results);
        File.WriteAllText(Path.ChangeExtension(path, "runtime.json"), details.Encode());
        return [.. ProcessResults(results), new Metric(new AllocationCount(), count)];
    }

    private static IEnumerable<string> Traces(BenchmarkCase benchmark)
        => Directory.Exists(benchmark.Config.ArtifactsPath) ? Directory.EnumerateFiles(benchmark.Config.ArtifactsPath, "*.nettrace") : [];

    private sealed class AllocationCount : IMetricDescriptor {
        public string Id => "alloc_count";
        public string DisplayName => Id;
        public string Legend => "Estimated managed object allocations per operation from randomized EventPipe samples";
        public string NumberFormat => "N3";
        public UnitType UnitType => UnitType.Dimensionless;
        public string Unit => "Count";
        public bool TheGreaterTheBetter => false;
        public int PriorityInCategory => 0;
        public bool GetIsAvailable(Metric metric) => true;
    }
}

file sealed class TraceReader {
    private const double SamplingMeanBytes = 100d * 1_024d;
    private static readonly Guid s_engine = EventSource.GetGuid(typeof(EngineEventSource));

    private readonly Dictionary<string, double> _observations = [with(StringComparer.Ordinal)];
    private Option<long> _open;
    private long _operations;
    private int _iterations;

    internal static (CaseReading Details, double AllocationsPerOperation) Read(string path, DiagnoserResults results) {
        TraceReader reader = new();
        using EventPipeEventSource source = new(path);
        source.Dynamic.All += reader.Window;
        source.Clr.AllocationSampling += reader.Allocated;
        source.Clr.MethodLoadVerbose += reader.Compiled;
        DigestValidator.Require(nameof(EventPipeEventSource), source.Process() && source.EventsLost is 0 && reader._open.IsNone && reader._operations > 0);
        DigestValidator.RequireEqual(nameof(IterationStage.Actual), results.Measurements.Count(CaseReading.Measured), reader._iterations);
        CaseReading details = new CaseReading {
            Totals = reader._observations.ToImmutableSortedDictionary(StringComparer.Ordinal),
            Benchmark = FullNameProvider.GetBenchmarkName(results.BenchmarkCase),
        }
            .Placed("operations", reader._operations)
            .Placed("iterations", reader._iterations)
            .Placed("sampling_mean_bytes", SamplingMeanBytes);
        return (details, reader._observations.GetValueOrDefault("alloc_count") / reader._operations);
    }

    private void Window(TraceEvent data)
        => (_open, _operations, _iterations) = (data.ProviderGuid == s_engine, (int)data.ID, _open.IsSome) switch {
            (true, EngineEventSource.WorkloadActualStartEventId, false) when data.PayloadValue(0) is long count && count > 0L =>
                (Some(count), _operations, _iterations),
            (true, EngineEventSource.WorkloadActualStopEventId, true) when data.PayloadValue(0) is long count && _open == Some(count) =>
                (None, _operations + count, _iterations + 1),
            (true, EngineEventSource.WorkloadActualStartEventId or EngineEventSource.WorkloadActualStopEventId, _) =>
                throw new InvalidDataException("Unpaired EventPipe workload events."),
            _ => (_open, _operations, _iterations),
        };

    private void Allocated(AllocationSampledTraceData sample) {
        if (_open.IsNone)
            return;

        DigestValidator.Require(nameof(sample.ObjectSize), sample.ObjectSize > 0);
        double weight = 0.5d + 0.5d / double.Tanh(sample.ObjectSize / (2d * SamplingMeanBytes));
        Add("alloc_count", weight);
        Add($"alloc_count/{sample.TypeName}", weight);
        Add($"alloc_bytes/{sample.TypeName}", sample.ObjectSize * weight);
        Add($"samples/{sample.TypeName}", 1d);
    }

    private void Compiled(MethodLoadUnloadVerboseTraceData method) {
        if (!method.IsJitted)
            return;

        Add($"{(_open.IsSome ? "actual" : "outside")}/jit_tier/{method.OptimizationTier}", 1d);
    }

    private void Add(string key, double value) => _observations[key] = _observations.GetValueOrDefault(key) + value;
}
