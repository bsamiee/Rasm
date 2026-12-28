using System.ComponentModel;
using System.Diagnostics;
using System.Text.Json;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Reports;

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MemoryMetric(string Id, string Legend, string NumberFormat, UnitType UnitType, string Unit) : IMetricDescriptor {
    internal static MemoryMetric Allocations { get; } = new("alloc_count", "Managed allocations per operation estimated from EventPipe samples", "N3", UnitType.Dimensionless, "Count");
    internal static MemoryMetric Live { get; } = Bytes("live_bytes", "Managed live bytes gained after full collection");
    internal static MemoryMetric Growth { get; } = Bytes("footprint_growth_bytes", "Signed footprint change after full collection, less the change in committed managed heap");
    internal static MemoryMetric Peak { get; } = Bytes("footprint_bytes", "Process memory peak above entry during the actual workload stage");
    internal static MemoryMetric ResidentPeak { get; } = Bytes("resident_peak_bytes", "Linux resident set peak during the actual workload stage");
    internal static ImmutableArray<MemoryMetric> Footprints { get; } = [Live, Growth, Peak, ResidentPeak];

    public string DisplayName => Id;
    public bool TheGreaterTheBetter => false;
    public int PriorityInCategory => 0;
    public bool GetIsAvailable(Metric metric) => true;

    private static MemoryMetric Bytes(string id, string description) => new(id, $"{description} in the final benchmark launch (bytes).", "N0", UnitType.Size, "B");
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class NativeMemoryHandler : IInProcessDiagnoserHandler {
    private (long? Process, long Committed, long Live) _start;
    private CaseReading _reading = new();

    public void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) {
        _ = signal switch {
            BenchmarkSignal.BeforeActualRun => Open(),
            BenchmarkSignal.AfterActualRun => Close(),
            _ => unit,
        };
        return ValueTask.CompletedTask;
    }

    public string SerializeResults() => JsonSerializer.Serialize(_reading, ReadingJson.Default.CaseReading);

    private Unit Open() {
        (long committed, long live) = CollectedHeap();
        _start = (Footprint()?.Current, committed, live);
        return ResetPeak();
    }

    private Unit Close() {
        long? peak = Footprint()?.Peak;
        (long committed, long live) = CollectedHeap();
        long? current = Footprint()?.Current;
        _reading = new CaseReading {
            Totals = new (MemoryMetric Metric, long? Bytes)[] {
                (MemoryMetric.Live, long.Max(0L, live - _start.Live)),
                (MemoryMetric.Growth, current - _start.Process - (committed - _start.Committed)),
                (MemoryMetric.Peak, peak - _start.Process is { } above ? long.Max(0L, above) : null),
                (MemoryMetric.ResidentPeak, OperatingSystem.IsLinux() ? peak : null),
            }.Where(static total => total.Bytes is not null)
                .ToImmutableSortedDictionary(static total => total.Metric.Id, static total => (double)total.Bytes.GetValueOrDefault(), StringComparer.Ordinal),
        };
        return unit;
    }

    private static (long Committed, long Live) CollectedHeap() {
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
        GCMemoryInfo heap = GC.GetGCMemoryInfo(GCKind.FullBlocking);
        return (heap.TotalCommittedBytes, heap.HeapSizeBytes - heap.FragmentedBytes);
    }

    // --- [PLATFORMS]

    private static (long Current, long Peak)? Footprint() {
        using Process? process = OperatingSystem.IsLinux() ? Process.GetCurrentProcess() : null;
        return (process, OperatingSystem.IsMacOS()) switch {
            ( { } linux, _) => (linux.WorkingSet64, linux.PeakWorkingSet64),
            (null, true) => DarwinKernel.Footprint(),
            (null, false) => null,
        };
    }

    private static Unit ResetPeak() {
        using FileStream? references = OperatingSystem.IsLinux() ? new("/proc/self/clear_refs", FileMode.Open, FileAccess.Write, FileShare.Read, bufferSize: 0) : null;
        references?.Write("5"u8);
        return OperatingSystem.IsMacOS() ? DarwinKernel.ResetPeakFootprint() : unit;
    }
}
