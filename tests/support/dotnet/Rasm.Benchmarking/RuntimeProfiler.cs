using System.Collections.Generic;
using System.Diagnostics.Tracing;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;
using Microsoft.Diagnostics.NETCore.Client;
using Microsoft.Diagnostics.Tracing;
using Microsoft.Diagnostics.Tracing.Parsers;
using Microsoft.Diagnostics.Tracing.Parsers.Clr;

namespace Rasm.Benchmarking;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RuntimeProfiler(EventPipeProfile profile) : EventPipeProfiler(profile, [Provider(profile)], performExtraBenchmarksRun: true), IDiagnoser {
    private static readonly Guid s_engine = EventSource.GetGuid(typeof(EngineEventSource));
    private const double SamplingMeanBytes = 100d * 1_024d;
    private FrozenSet<string> _prior = [];
    private Option<long> _open;
    private long _operations;
    private int _iterations;
    private ImmutableSortedDictionary<string, double> _observations = ImmutableSortedDictionary.Create<string, double>(StringComparer.Ordinal);

    private static EventPipeProvider Provider(EventPipeProfile profile)
        => new(ClrTraceEventParser.ProviderName, EventLevel.Verbose, (long)(ClrTraceEventParser.Keywords.AllocationSampling |
            ClrTraceEventParser.Keywords.Jit | ClrTraceEventParser.Keywords.Type |
            (profile is EventPipeProfile.CpuSampling ? ClrTraceEventParser.Keywords.Default : ClrTraceEventParser.Keywords.None)));

    async ValueTask IDiagnoser.HandleAsync(HostSignal signal, DiagnoserActionParameters parameters, CancellationToken cancellationToken) {
        _prior = signal switch {
            HostSignal.BeforeAnythingElse => [with(StringComparer.Ordinal), .. Traces(parameters.BenchmarkCase)],
            _ => _prior,
        };
        await HandleAsync(signal, parameters, cancellationToken).ConfigureAwait(false);
    }

    IEnumerable<Metric> IDiagnoser.ProcessResults(DiagnoserResults results) {
        string path = Traces(results.BenchmarkCase).Single(file => !_prior.Contains(file));
        using EventPipeEventSource source = new(path);
        (_open, _operations, _iterations, _observations) = (None, 0L, 0, _observations.Clear());
        source.Dynamic.All += Window;
        source.Clr.AllocationSampling += Allocated;
        source.Clr.MethodLoadVerbose += Compiled;
        DigestValidator.Require(nameof(EventPipeEventSource), source.Process() && source.EventsLost is 0 && _open.IsNone && _operations > 0);
        DigestValidator.RequireEqual(nameof(IterationStage.Actual), results.Measurements.Count(static sample =>
            sample is { IterationMode: IterationMode.Workload, IterationStage: IterationStage.Actual }), _iterations);
        double count = _observations.GetValueOrDefault("alloc_count") / _operations;
        CaseReading details = new CaseReading { Totals = _observations, Benchmark = FullNameProvider.GetBenchmarkName(results.BenchmarkCase) }.Placed("operations", _operations).Placed("iterations", _iterations)
            .Placed("sampling_mean_bytes", SamplingMeanBytes);
        File.WriteAllText(Path.ChangeExtension(path, "runtime.json"), details.Encode());
        return [.. ProcessResults(results), new Metric(AllocationCount.Instance, count)];
    }

    private static IEnumerable<string> Traces(BenchmarkCase benchmark)
        => Directory.EnumerateFiles(benchmark.Config.ArtifactsPath, "*.nettrace");

    private void Window(TraceEvent data)
        => (_open, _operations, _iterations) = (data.ProviderGuid == s_engine, (int)data.ID, _open.IsSome) switch {
            (true, EngineEventSource.WorkloadActualStartEventId, false) when data.PayloadValue(0) is long count && count > 0L => (Some(count), _operations, _iterations),
            (true, EngineEventSource.WorkloadActualStopEventId, true) when data.PayloadValue(0) is long count && _open == Some(count) => (None, _operations + count, _iterations + 1),
            (true, EngineEventSource.WorkloadActualStartEventId or EngineEventSource.WorkloadActualStopEventId, _) => throw new InvalidDataException("Unpaired EventPipe workload events."),
            _ => (_open, _operations, _iterations),
        };

    private void Allocated(AllocationSampledTraceData sample) => _ = _open.Iter(_ => {
        DigestValidator.Require(nameof(sample.ObjectSize), sample.ObjectSize > 0);
        double weight = 0.5d + 0.5d / double.Tanh(sample.ObjectSize / (2d * SamplingMeanBytes));
        Add("alloc_count", weight);
        Add($"alloc_count/{sample.TypeName}", weight);
        Add($"alloc_bytes/{sample.TypeName}", sample.ObjectSize * weight);
        Add($"samples/{sample.TypeName}", 1d);
    });

    private void Compiled(MethodLoadUnloadVerboseTraceData method)
        => _ = Optional(method).Filter(static loaded => loaded.IsJitted).Iter(loaded =>
            Add($"{(_open.IsSome ? "actual" : "outside")}/jit_tier/{loaded.OptimizationTier}", 1d));

    private void Add(string key, double value) => _observations = _observations.SetItem(key, value + _observations.GetValueOrDefault(key));

    private sealed class AllocationCount : IMetricDescriptor {
        internal static AllocationCount Instance { get; } = new();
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
