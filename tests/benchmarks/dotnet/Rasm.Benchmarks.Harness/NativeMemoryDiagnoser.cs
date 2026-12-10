using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Analysers;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;
using BenchmarkDotNet.Validators;
using ValidationError = BenchmarkDotNet.Validators.ValidationError;

namespace Rasm.Benchmarks.Harness;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record NativeMemoryReading(long DeltaBytes, long PeakFootprintBytes, long? IntervalPeakBytes);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class NativeMemoryDiagnoser : IInProcessDiagnoser {

    // --- [CONSTANTS]

    public const string StableFootprint = nameof(StableFootprint);
    public static NativeMemoryDiagnoser Default { get; } = new();

    private static readonly IMetricDescriptor s_deltaBytes = new NativeMetricDescriptor("NativeFootprintDeltaBytes", "Native Delta", "Estimated footprint change across actual run, less managed committed heap growth (bytes)", "N0", UnitType.Size, "B", priority: 1);
    private static readonly IMetricDescriptor s_peakBytes = new NativeMetricDescriptor("NativePeakFootprintBytes", "Native Peak", "Peak lifetime process footprint on macOS or peak working set on other hosts (bytes)", "N0", UnitType.Size, "B", priority: 2);
    private static readonly IMetricDescriptor s_intervalPeakBytes = new NativeMetricDescriptor("NativeIntervalPeakBytes", "Interval Peak", "Process footprint peak over the macOS kernel accounting interval (bytes)", "N0", UnitType.Size, "B", priority: 3);

    private readonly ConcurrentDictionary<BenchmarkCase, NativeMemoryReading> _readings = [];

    // --- [IDIAGNOSER]

    public IEnumerable<string> Ids => [nameof(NativeMemoryDiagnoser)];

    public IEnumerable<IExporter> Exporters => [];

    public IEnumerable<IAnalyser> Analysers => [];

    public RunMode GetRunMode(BenchmarkCase benchmarkCase) => RunMode.NoOverhead;

    public ValueTask HandleAsync(HostSignal signal, DiagnoserActionParameters parameters, CancellationToken cancellationToken) => default;

    public void DisplayResults(ILogger logger) { }

    public IAsyncEnumerable<ValidationError> ValidateAsync(ValidationParameters validationParameters) => AsyncEnumerable.Empty<ValidationError>();

    public IEnumerable<Metric> ProcessResults(DiagnoserResults results) =>
        _readings.TryGetValue(results.BenchmarkCase, out NativeMemoryReading? reading)
            ? [
                new Metric(s_deltaBytes, reading.DeltaBytes),
                new Metric(s_peakBytes, reading.PeakFootprintBytes),
                .. reading.IntervalPeakBytes is { } interval ? new[] { new Metric(s_intervalPeakBytes, interval) } : [],
            ]
            : [];

    // --- [IN_PROCESS]

    public InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) =>
        new(typeof(NativeMemoryDiagnoserHandler), benchmarkCase.Descriptor.HasCategory(StableFootprint) ? StableFootprint : null);

    public void DeserializeResults(BenchmarkCase benchmarkCase, string serializedResults) =>
        _readings[benchmarkCase] = serializedResults.Split('|') switch {
            [var deltaText, var peakText, var intervalText] => new NativeMemoryReading(
                long.Parse(deltaText, CultureInfo.InvariantCulture),
                long.Parse(peakText, CultureInfo.InvariantCulture),
                intervalText.Length is 0 ? null : long.Parse(intervalText, CultureInfo.InvariantCulture)),
            _ => throw new InvalidDataException("Invalid native footprint diagnoser result."),
        };

    private sealed class NativeMetricDescriptor(string id, string displayName, string legend, string numberFormat, UnitType unitType, string unitLabel, int priority) : IMetricDescriptor {
        public string Id => id;
        public string DisplayName => displayName;
        public string Legend => legend;
        public string NumberFormat => numberFormat;
        public UnitType UnitType => unitType;
        public string Unit => unitLabel;
        public bool TheGreaterTheBetter => false;
        public int PriorityInCategory => priority;
        public bool GetIsAvailable(Metric metric) => true;
    }
}

public sealed partial class NativeMemoryDiagnoserHandler : IInProcessDiagnoserHandler {
    private const int RusageInfoV6 = 6;

    private (long Footprint, long CommittedHeap) _before;
    private NativeMemoryReading _reading = new(0L, 0L, IntervalPeakBytes: null);
    private bool _requireStableFootprint;

    public void Initialize(string? serializedConfig) => _requireStableFootprint = serializedConfig is NativeMemoryDiagnoser.StableFootprint;

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) {
        _ = signal switch {
            BenchmarkSignal.BeforeActualRun => RecordBefore(),
            BenchmarkSignal.AfterActualRun => RecordAfter(),
            BenchmarkSignal.BeforeEngine or BenchmarkSignal.BeforeExtraIteration or BenchmarkSignal.AfterExtraIteration or BenchmarkSignal.AfterEngine or BenchmarkSignal.SeparateLogic => unit,
        };
        return default;
    }

    private Unit RecordBefore() {
        GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, blocking: true);
        _before = (SampleFootprint().CurrentBytes, GC.GetGCMemoryInfo().TotalCommittedBytes);
        return unit;
    }

    private Unit RecordAfter() {
        GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, blocking: true);
        (long current, long peak, long? intervalPeak) = SampleFootprint();
        long heapDelta = GC.GetGCMemoryInfo().TotalCommittedBytes - _before.CommittedHeap;
        _reading = new NativeMemoryReading(current - _before.Footprint - heapDelta, peak, intervalPeak);
        DigestValidator.Require("NativeFootprint.Stable", !_requireStableFootprint || _reading.DeltaBytes <= 0L);
        return unit;
    }

    public string SerializeResults() =>
        string.Create(CultureInfo.InvariantCulture, $"{_reading.DeltaBytes}|{_reading.PeakFootprintBytes}|{_reading.IntervalPeakBytes}");

    private static (long CurrentBytes, long PeakBytes, long? IntervalPeakBytes) SampleFootprint() =>
        OperatingSystem.IsMacOS() ? SampleDarwinFootprint() : SampleWorkingSet();

    private static (long CurrentBytes, long PeakBytes, long? IntervalPeakBytes) SampleWorkingSet() {
        using Process process = Process.GetCurrentProcess();
        return (process.WorkingSet64, process.PeakWorkingSet64, null);
    }

    private static (long CurrentBytes, long PeakBytes, long? IntervalPeakBytes) SampleDarwinFootprint() {
        int result = ProcPidRusage(Environment.ProcessId, RusageInfoV6, out RusageInfoV6Layout info);
        return result is 0
            ? ((long)info.PhysFootprint, (long)info.LifetimeMaxPhysFootprint, (long)info.IntervalMaxPhysFootprint)
            : throw new Win32Exception(Marshal.GetLastPInvokeError(), "proc_pid_rusage(RUSAGE_INFO_V6) failed.");
    }

    [LibraryImport("libSystem.B.dylib", EntryPoint = "proc_pid_rusage", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static partial int ProcPidRusage(int pid, int flavor, out RusageInfoV6Layout buffer);

    [StructLayout(LayoutKind.Explicit, Size = 464)]
    private readonly struct RusageInfoV6Layout {
        [FieldOffset(72)]
        public readonly ulong PhysFootprint;

        [FieldOffset(240)]
        public readonly ulong LifetimeMaxPhysFootprint;

        [FieldOffset(280)]
        public readonly ulong IntervalMaxPhysFootprint;
    }
}
