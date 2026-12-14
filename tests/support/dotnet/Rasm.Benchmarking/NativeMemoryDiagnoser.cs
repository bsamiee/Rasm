using System.Collections.Generic;
using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Footprint(long CurrentBytes, long IntervalPeakBytes);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class NativeMemoryDiagnoser() : CaseDiagnoser(nameof(NativeMemoryDiagnoser)) {
    public const string StableFootprint = nameof(StableFootprint);

    public static NativeMemoryDiagnoser Default { get; } = new();

    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase)
        => new(typeof(NativeMemoryHandler), JsonSerializer.Serialize(benchmarkCase.Descriptor.HasCategory(StableFootprint), ReadingJson.Default.Boolean));

    private protected override IEnumerable<Metric> Metrics(CaseReading reading)
        => reading.Totals.Select(static total => new Metric(new BytesDescriptor(total.Key), total.Value));

    private sealed record BytesDescriptor(string Id) : IMetricDescriptor {
        public string DisplayName => Id;
        public string Legend => $"{Id} across the actual stage, the largest of its launches (bytes)";
        public string NumberFormat => "N0";
        public UnitType UnitType => UnitType.Size;
        public string Unit => "B";
        public bool TheGreaterTheBetter => false;
        public int PriorityInCategory => 0;
        public bool GetIsAvailable(Metric metric) => true;
    }
}

public sealed class NativeMemoryHandler : IInProcessDiagnoserHandler {
    private const string Status = "/proc/self/status";
    private const string ClearRefs = "/proc/self/clear_refs";
    private const string ResetPeak = "5";
    private const long Kibibyte = 1_024L;

    private bool _stable;
    private (Footprint Footprint, long CommittedHeap, long Live) _before;
    private CaseReading _reading = new();

    public void Initialize(string? serializedConfig) => _stable = JsonSerializer.Deserialize(serializedConfig ?? throw new InvalidDataException(), ReadingJson.Default.Boolean);

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) {
        _ = signal switch {
            BenchmarkSignal.BeforeActualRun => Opened(),
            BenchmarkSignal.AfterActualRun => Closed(),
            _ => unit,
        };
        return ValueTask.CompletedTask;
    }

    public string SerializeResults() => _reading.Encode();

    // --- [STAGE]

    private Unit Opened() {
        Settle();
        _before = (from reset in Reset() from footprint in Sample() select (footprint, CommittedHeap(), GC.GetTotalMemory(forceFullCollection: false))).ThrowIfFail();
        return unit;
    }

    private Unit Closed() {
        Settle();
        (long retained, long peak) = Sample()
            .Map(after => (after.CurrentBytes - _before.Footprint.CurrentBytes - (CommittedHeap() - _before.CommittedHeap), after.IntervalPeakBytes - _before.Footprint.CurrentBytes))
            .ThrowIfFail();
        CaseReading heap = new CaseReading().Total("live_bytes", long.Max(0, GC.GetTotalMemory(forceFullCollection: false) - _before.Live));
        _reading = (OperatingSystem.IsMacOS(), OperatingSystem.IsLinux()) switch {
            (true, _) => heap.Total("footprint_growth_bytes", retained).Total("footprint_bytes", peak),
            (_, true) => heap.Total("footprint_growth_bytes", retained).Total("footprint_bytes", peak).Total("resident_peak_bytes", peak + _before.Footprint.CurrentBytes),
            _ => heap,
        };
        return (_stable, retained) switch {
            (true, > 0L) => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture,
                $"Case in category {NativeMemoryDiagnoser.StableFootprint} retained {retained} native bytes across its actual stage.")),
            _ => unit,
        };
    }

    // --- [SOURCES]

    private static void Settle() {
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
    }

    private static long CommittedHeap() => GC.GetGCMemoryInfo(GCKind.FullBlocking).TotalCommittedBytes;

    private static Fin<Unit> Reset()
        => OperatingSystem.IsMacOS() ? DarwinKernel.ResetFootprintInterval()
        : OperatingSystem.IsLinux() ? Try.lift(fun(static () => File.WriteAllText(ClearRefs, ResetPeak))).Run() : unit;

    private static Fin<Footprint> Sample()
        => OperatingSystem.IsMacOS() ? DarwinKernel.ProcessFootprint()
        : !OperatingSystem.IsLinux() ? new Footprint() : Try.lift(static () => File.ReadLines(Status).Aggregate((Current: (long?)null, Peak: (long?)null), static (held, line) => line.IndexOf(':', StringComparison.Ordinal) switch {
            >= 0 and var at when line.AsSpan(0, at) is "VmRSS" => (Kibibytes(line.AsSpan(at + 1)), held.Peak),
            >= 0 and var at when line.AsSpan(0, at) is "VmHWM" => (held.Current, Kibibytes(line.AsSpan(at + 1))),
            _ => held,
        }) switch {
            (long current, long peak) => new Footprint(current, peak),
            _ => throw new InvalidDataException($"Missing VmRSS or VmHWM in {Status}."),
        }).Run();

    private static long Kibibytes(ReadOnlySpan<char> field)
        => field.Trim() is var quantity && quantity.EndsWith("kB", StringComparison.Ordinal)
            && long.TryParse(quantity[..^"kB".Length].Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out long count)
            ? checked(count * Kibibyte)
            : throw new InvalidDataException($"Invalid process memory reading '{field}' in {Status}.");
}
