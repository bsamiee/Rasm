using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record MemoryMetric(string Id, string Legend, string NumberFormat, UnitType UnitType, string Unit) : IMetricDescriptor {
    internal static MemoryMetric Allocations { get; } = new("alloc_count", "Managed allocations per operation estimated from EventPipe samples", "N3", UnitType.Dimensionless, "Count");
    internal static MemoryMetric Live { get; } = Bytes("live_bytes", "Managed live bytes gained after full collection");
    internal static MemoryMetric Growth { get; } = Bytes("footprint_growth_bytes", "Signed footprint change after full collection, adjusted for managed heap commitment");
    internal static MemoryMetric Peak { get; } = Bytes("footprint_bytes", "Process memory peak above entry during the actual workload stage");
    internal static MemoryMetric ResidentPeak { get; } = Bytes("resident_peak_bytes", "Linux resident set peak during the actual workload stage");
    internal static ImmutableArray<MemoryMetric> Footprints { get; } = [Live, Growth, Peak, ResidentPeak];

    public string DisplayName => Id;
    public bool TheGreaterTheBetter => false;
    public int PriorityInCategory => 0;
    public bool GetIsAvailable(Metric metric) => true;

    private static MemoryMetric Bytes(string id, string description) => new(id, $"{description} in the final benchmark launch (bytes).", "N0", UnitType.Size, "B");
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class NativeMemoryCollector() : CaseDiagnoser(nameof(NativeMemoryCollector)) {
    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) => new(typeof(NativeMemoryHandler), serializedConfig: null);

    private protected override IEnumerable<Metric> Metrics(CaseReading reading)
        => MemoryMetric.Footprints.Select(metric => reading.Totals.TryGetValue(metric.Id, out double value) ? new Metric(metric, value) : null).OfType<Metric>();
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class NativeMemoryHandler : IInProcessDiagnoserHandler {
    private const string ClearReferencesPath = "/proc/self/clear_refs";

    private abstract record Stage {
        internal sealed record Started(long? ProcessBytes, long CommittedBytes, long LiveBytes) : Stage;
        internal sealed record Stopped(CaseReading Reading) : Stage;
        internal sealed record Finished(CaseReading Reading, CancellationToken Cancellation) : Stage;
    }

    private Stage? _stage;

    public void Initialize(string? serializedConfig) => _stage = null;

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) {
        Stage? stage = Interlocked.Exchange(ref _stage, value: null);
        cancellationToken.ThrowIfCancellationRequested();
        _stage = (signal, stage) switch {
            (BenchmarkSignal.BeforeActualRun, null) => Opened(cancellationToken),
            (BenchmarkSignal.AfterActualRun, Stage.Started start) => new Stage.Stopped(Closed(start, cancellationToken)),
            (BenchmarkSignal.AfterEngine, Stage.Stopped stopped) => new Stage.Finished(stopped.Reading, cancellationToken),
            (BenchmarkSignal.BeforeActualRun, _) => throw new InvalidOperationException("The native memory stage received more than one actual workload start."),
            (BenchmarkSignal.AfterActualRun, _) => throw new InvalidOperationException("The native memory stage received an actual workload stop without an open stage."),
            (BenchmarkSignal.AfterEngine, _) => throw new InvalidOperationException("The native memory stage requires one actual workload start and stop before engine completion."),
            _ => stage,
        };
        return ValueTask.CompletedTask;
    }

    public string SerializeResults() {
        Stage.Finished finished = _stage as Stage.Finished ?? throw new InvalidOperationException("The native memory stage has no completed launch.");
        finished.Cancellation.ThrowIfCancellationRequested();
        return finished.Reading.Encode();
    }

    private static Stage.Started Opened(CancellationToken cancellationToken) {
        (long committed, long live) = CollectHeap();
        cancellationToken.ThrowIfCancellationRequested();
        long? process = Sample()?.CurrentBytes;
        cancellationToken.ThrowIfCancellationRequested();
        _ = OperatingSystem.IsMacOS() ? DarwinKernel.ResetFootprintInterval().ThrowIfFail()
            : Optional(OperatingSystem.IsLinux() ? ClearReferencesPath : null).Iter(static path => {
                using FileStream stream = new(path, FileMode.Open, FileAccess.Write, FileShare.Read, bufferSize: 0);
                stream.Write("5"u8);
            });
        cancellationToken.ThrowIfCancellationRequested();
        return new(process, committed, live);
    }

    private static CaseReading Closed(Stage.Started entry, CancellationToken cancellationToken) {
        long? peak = Sample()?.IntervalPeakBytes;
        cancellationToken.ThrowIfCancellationRequested();
        (long committed, long live) = CollectHeap();
        cancellationToken.ThrowIfCancellationRequested();
        long? current = Sample()?.CurrentBytes;
        cancellationToken.ThrowIfCancellationRequested();

        CaseReading managed = new CaseReading().Total(MemoryMetric.Live.Id, long.Max(0L, live - entry.LiveBytes));
        return (entry.ProcessBytes, current, peak) switch {
            (long start, long end, long highWater) => WithFootprint(managed, start, end, highWater, committed - entry.CommittedBytes),
            (null, null, null) => managed,
            _ => throw new InvalidOperationException("Process memory readings are incomplete for the actual workload stage."),
        };
    }

    private static CaseReading WithFootprint(CaseReading managed, long start, long end, long peak, long committedGrowth) {
        CaseReading reading = managed
            .Total(MemoryMetric.Growth.Id, checked(end - start - committedGrowth))
            .Total(MemoryMetric.Peak.Id, long.Max(0L, peak - start));
        return OperatingSystem.IsLinux() ? reading.Total(MemoryMetric.ResidentPeak.Id, peak) : reading;
    }

    private static (long CommittedBytes, long LiveBytes) CollectHeap() {
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
        GCMemoryInfo heap = GC.GetGCMemoryInfo(GCKind.FullBlocking);
        return (heap.TotalCommittedBytes, heap.HeapSizeBytes - heap.FragmentedBytes);
    }

    private static Footprint? Sample() {
        using Process? process = OperatingSystem.IsLinux() ? Process.GetCurrentProcess() : null;
        return process switch {
            { WorkingSet64: > 0 and var current, PeakWorkingSet64: > 0 and var peak } => new Footprint(current, peak),
            not null => throw new InvalidDataException("Linux did not report current and peak resident memory for the benchmark process."),
            _ when OperatingSystem.IsMacOS() => DarwinKernel.ProcessFootprint().ThrowIfFail(),
            _ => null,
        };
    }
}
