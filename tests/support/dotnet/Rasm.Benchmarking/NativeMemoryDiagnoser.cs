using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

file sealed record MemoryMetric(string Id, string Description) : IMetricDescriptor {
    internal static readonly MemoryMetric Live = new("live_bytes", "Managed live bytes gained after full collection");
    internal static readonly MemoryMetric Growth = new("footprint_growth_bytes", "Signed footprint change after full collection, adjusted for managed heap commitment");
    internal static readonly MemoryMetric Peak = new("footprint_bytes", "Process memory peak above entry during the actual workload stage");
    internal static readonly MemoryMetric ResidentPeak = new("resident_peak_bytes", "Linux resident set peak during the actual workload stage");
    internal static ImmutableArray<MemoryMetric> All { get; } = [Live, Growth, Peak, ResidentPeak];

    public string DisplayName => Id;
    public string Legend => $"{Description}. Largest value across launches (bytes).";
    public string NumberFormat => "N0";
    public UnitType UnitType => UnitType.Size;
    public string Unit => "B";
    public bool TheGreaterTheBetter => false;
    public int PriorityInCategory => 0;
    public bool GetIsAvailable(Metric metric) => true;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class NativeMemoryCollector() : CaseDiagnoser(nameof(NativeMemoryCollector)) {
    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) => new(typeof(NativeMemoryHandler), serializedConfig: null);

    private protected override IEnumerable<Metric> Metrics(CaseReading reading)
        => MemoryMetric.All.Select(metric => reading.Totals.TryGetValue(metric.Id, out double value) ? new Metric(metric, value) : null).OfType<Metric>();
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class NativeMemoryHandler : IInProcessDiagnoserHandler {
    private const string StatusPath = "/proc/self/status";
    private const string ClearReferencesPath = "/proc/self/clear_refs";
    private const int BytesPerKibibyte = 1 << 10;

    private (long? CurrentBytes, GCMemoryInfo Heap)? _entry;
    private CaseReading? _reading;

    public void Initialize(string? serializedConfig) => (_entry, _reading) = (null, null);

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) {
        _ = (signal, cancellationToken.IsCancellationRequested) switch {
            (_, true) => Canceled(cancellationToken),
            (BenchmarkSignal.BeforeActualRun, _) => Opened(cancellationToken),
            (BenchmarkSignal.AfterActualRun, _) => Closed(cancellationToken),
            (BenchmarkSignal.AfterEngine, _) when _entry is not null => throw new InvalidOperationException("The native memory stage ended without an actual workload stop."),
            _ => unit,
        };
        return ValueTask.CompletedTask;
    }

    public string SerializeResults() => (_reading ?? new CaseReading()).Encode();

    private Unit Opened(CancellationToken cancellationToken) {
        if (_entry is not null || _reading is not null) {
            throw new InvalidOperationException("The native memory stage already received an actual workload start.");
        }

        GCMemoryInfo heap = CollectHeap();
        cancellationToken.ThrowIfCancellationRequested();
        ResetPeak();
        long? current = Sample()?.CurrentBytes;
        cancellationToken.ThrowIfCancellationRequested();
        _entry = (current, heap);
        return unit;
    }

    private Unit Closed(CancellationToken cancellationToken) {
        var entry = _entry ?? throw new InvalidOperationException("The native memory stage received an actual workload stop without a start.");
        _entry = null;
        long? peak = Sample()?.IntervalPeakBytes;
        GCMemoryInfo heap = CollectHeap();
        long? current = Sample()?.CurrentBytes;
        cancellationToken.ThrowIfCancellationRequested();

        CaseReading managed = new CaseReading().Total(MemoryMetric.Live.Id, long.Max(0L, LiveBytes(heap) - LiveBytes(entry.Heap)));
        _reading = (entry.CurrentBytes, current, peak) switch {
            (long start, long end, long highWater) => WithFootprint(managed, start, end, highWater, heap.TotalCommittedBytes - entry.Heap.TotalCommittedBytes),
            (null, null, null) => managed,
            _ => throw new InvalidOperationException("Process memory readings are incomplete for the actual workload stage."),
        };
        return unit;
    }

    private Unit Canceled(CancellationToken cancellationToken) {
        (_entry, _reading) = (null, null);
        throw new OperationCanceledException(cancellationToken);
    }

    private static CaseReading WithFootprint(CaseReading managed, long start, long end, long peak, long committedGrowth) {
        CaseReading reading = managed
            .Total(MemoryMetric.Growth.Id, checked(end - start - committedGrowth))
            .Total(MemoryMetric.Peak.Id, long.Max(0L, peak - start));
        return OperatingSystem.IsLinux() ? reading.Total(MemoryMetric.ResidentPeak.Id, peak) : reading;
    }

    private static long LiveBytes(GCMemoryInfo heap) => heap.HeapSizeBytes - heap.FragmentedBytes;

    private static GCMemoryInfo CollectHeap() {
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
        return GC.GetGCMemoryInfo(GCKind.FullBlocking);
    }

    private static void ResetPeak() {
        if (OperatingSystem.IsMacOS()) {
            _ = DarwinKernel.ResetFootprintInterval().ThrowIfFail();
        }
        else if (OperatingSystem.IsLinux()) {
            using FileStream stream = new(ClearReferencesPath, FileMode.Open, FileAccess.Write);
            stream.Write("5"u8);
        }
    }

    private static Footprint? Sample()
        => OperatingSystem.IsMacOS() ? DarwinKernel.ProcessFootprint().ThrowIfFail()
        : OperatingSystem.IsLinux() ? ReadLinuxFootprint()
        : null;

    private static Footprint ReadLinuxFootprint() {
        ReadOnlySpan<char> status = File.ReadAllText(StatusPath);
        return new Footprint(ReadKibibytes(status, "\nVmRSS:"), ReadKibibytes(status, "\nVmHWM:"));
    }

    private static long ReadKibibytes(ReadOnlySpan<char> status, string key) {
        ReadOnlySpan<char> name = key.AsSpan(1, key.Length - 2);
        int start = status.IndexOf(key, StringComparison.Ordinal);
        if (start < 0) {
            throw new InvalidDataException($"Missing {name} in {StatusPath}.");
        }

        ReadOnlySpan<char> tail = status[(start + key.Length)..];
        ReadOnlySpan<char> field = tail[..(tail.IndexOf('\n') switch { -1 => tail.Length, var end => end })].Trim();
        return field.EndsWith(" kB", StringComparison.Ordinal)
            && long.TryParse(field[..^" kB".Length].Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out long count)
            && count <= long.MaxValue / BytesPerKibibyte
                ? count * BytesPerKibibyte
                : throw new InvalidDataException($"Invalid {name} value '{field}' in {StatusPath}.");
    }
}
