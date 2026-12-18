using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Text;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

file sealed record MemoryMetric(string Id, string Description) : IMetricDescriptor {
    internal static MemoryMetric Live { get; } = new("live_bytes", "Managed live bytes gained after full collection");
    internal static MemoryMetric Growth { get; } = new("footprint_growth_bytes", "Signed footprint change after full collection, adjusted for managed heap commitment");
    internal static MemoryMetric Peak { get; } = new("footprint_bytes", "Process memory peak above entry during the actual workload stage");
    internal static MemoryMetric ResidentPeak { get; } = new("resident_peak_bytes", "Linux resident set peak during the actual workload stage");
    internal static ImmutableArray<MemoryMetric> All { get; } = [Live, Growth, Peak, ResidentPeak];

    public string DisplayName => Id;
    public string Legend => $"{Description} in the final benchmark launch (bytes).";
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

    private ((long? ProcessBytes, long CommittedBytes, long LiveBytes)? Start, CaseReading? Stopped, (CaseReading Reading, CancellationToken Cancellation)? Finished) _stage;

    public void Initialize(string? serializedConfig) => _stage = default;

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) {
        var stage = _stage;
        _stage = default;
        cancellationToken.ThrowIfCancellationRequested();
        _stage = (signal, stage) switch {
            (BenchmarkSignal.BeforeActualRun, (null, null, null)) => (Opened(cancellationToken), null, null),
            (BenchmarkSignal.AfterActualRun, ({ } start, null, null)) => (null, Closed(start, cancellationToken), null),
            (BenchmarkSignal.AfterEngine, (null, { } reading, null)) => (null, null, (reading, cancellationToken)),
            (BenchmarkSignal.BeforeActualRun, _) => throw new InvalidOperationException("The native memory stage received more than one actual workload start."),
            (BenchmarkSignal.AfterActualRun, _) => throw new InvalidOperationException("The native memory stage received an actual workload stop without an open stage."),
            (BenchmarkSignal.AfterEngine, _) => throw new InvalidOperationException("The native memory stage requires one actual workload start and stop before engine completion."),
            _ => stage,
        };
        return ValueTask.CompletedTask;
    }

    public string SerializeResults() {
        var (reading, cancellation) = _stage.Finished ?? throw new InvalidOperationException("The native memory stage has no completed launch.");
        cancellation.ThrowIfCancellationRequested();
        return reading.Encode();
    }

    private static (long? ProcessBytes, long CommittedBytes, long LiveBytes) Opened(CancellationToken cancellationToken) {
        var (committed, live) = CollectHeap();
        cancellationToken.ThrowIfCancellationRequested();
        long? process = Sample()?.CurrentBytes;
        cancellationToken.ThrowIfCancellationRequested();
        ResetPeak();
        cancellationToken.ThrowIfCancellationRequested();
        return (process, committed, live);
    }

    private static CaseReading Closed((long? ProcessBytes, long CommittedBytes, long LiveBytes) entry, CancellationToken cancellationToken) {
        long? peak = Sample()?.IntervalPeakBytes;
        cancellationToken.ThrowIfCancellationRequested();
        var (committed, live) = CollectHeap();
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

    private static void ResetPeak() {
        if (OperatingSystem.IsMacOS()) {
            _ = DarwinKernel.ResetFootprintInterval().ThrowIfFail();
        }
        else if (OperatingSystem.IsLinux()) {
            using FileStream stream = new(ClearReferencesPath, FileMode.Open, FileAccess.Write, FileShare.Read, bufferSize: 0);
            stream.Write("5"u8);
        }
    }

    private static Footprint? Sample()
        => OperatingSystem.IsMacOS() ? DarwinKernel.ProcessFootprint().ThrowIfFail()
        : OperatingSystem.IsLinux() ? ReadLinuxFootprint()
        : null;

    private static Footprint ReadLinuxFootprint() {
        ReadOnlySpan<byte> status = File.ReadAllBytes(StatusPath);
        return new Footprint(ReadKibibytes(status, "\nVmRSS:"u8), ReadKibibytes(status, "\nVmHWM:"u8));
    }

    private static long ReadKibibytes(ReadOnlySpan<byte> status, ReadOnlySpan<byte> key) {
        int start = status.IndexOf(key);
        if (start < 0) {
            throw new InvalidDataException($"Missing {Encoding.UTF8.GetString(key[1..^1])} in {StatusPath}.");
        }

        ReadOnlySpan<byte> tail = status[(start + key.Length)..];
        ReadOnlySpan<byte> line = tail[..(tail.IndexOf((byte)'\n') switch { -1 => tail.Length, var end => end })];
        ReadOnlySpan<byte> field = line[Ascii.Trim(line)];
        ReadOnlySpan<byte> unitSuffix = " kB"u8;
        return field.EndsWith(unitSuffix)
            && long.TryParse(field[..^unitSuffix.Length], NumberStyles.None, CultureInfo.InvariantCulture, out long count)
            && count <= long.MaxValue / BytesPerKibibyte
                ? count * BytesPerKibibyte
                : throw new InvalidDataException($"Invalid {Encoding.UTF8.GetString(key[1..^1])} value '{Encoding.UTF8.GetString(field)}' in {StatusPath}.");
    }
}
