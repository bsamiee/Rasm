using System.Collections.Concurrent;
using System.Collections.Generic;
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

public sealed record NativeMemoryReading(long DeltaBytes, long PeakFootprintBytes);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class NativeMemoryDiagnoser : IInProcessDiagnoser {

    // --- [CONSTANTS]

    public static NativeMemoryDiagnoser Default { get; } = new();

    private static readonly IMetricDescriptor s_deltaBytes = new NativeMetricDescriptor("NativeFootprintDeltaBytes", "Native Delta", "Net physical footprint change across actual run (bytes)", "N0", UnitType.Size, "B", priority: 1);
    private static readonly IMetricDescriptor s_peakBytes = new NativeMetricDescriptor("NativePeakFootprintBytes", "Native Peak", "Peak lifetime physical memory footprint (bytes)", "N0", UnitType.Size, "B", priority: 2);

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
            ]
            : [];

    // --- [IN_PROCESS]

    public InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) =>
        new(typeof(NativeMemoryDiagnoserHandler), serializedConfig: null);

    public void DeserializeResults(BenchmarkCase benchmarkCase, string serializedResults) {
        if (serializedResults.Split('|') is not [var deltaText, var peakText])
            return;
        if (!long.TryParse(deltaText, CultureInfo.InvariantCulture, out long delta)
            || !long.TryParse(peakText, CultureInfo.InvariantCulture, out long peak)) {
            return;
        }
        _readings[benchmarkCase] = new NativeMemoryReading(delta, peak);
    }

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
    private const int RusageInfoV4 = 4;

    private long _beforeFootprint;
    private long _afterFootprint;
    private long _peakFootprint;

    public void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) {
        _ = signal switch {
            BenchmarkSignal.BeforeActualRun => RecordBefore(),
            BenchmarkSignal.AfterActualRun => RecordAfter(),
            BenchmarkSignal.BeforeEngine or BenchmarkSignal.BeforeExtraIteration or BenchmarkSignal.AfterExtraIteration or BenchmarkSignal.AfterEngine or BenchmarkSignal.SeparateLogic => unit,
        };
        return default;
    }

    private Unit RecordBefore() {
        (_beforeFootprint, _) = SampleFootprint();
        return unit;
    }

    private Unit RecordAfter() {
        (_afterFootprint, _peakFootprint) = SampleFootprint();
        return unit;
    }

    public string SerializeResults() =>
        string.Create(CultureInfo.InvariantCulture, $"{_afterFootprint - _beforeFootprint}|{_peakFootprint}");

    internal static (long CurrentBytes, long PeakBytes) SampleFootprint() =>
        OperatingSystem.IsMacOS() ? SampleDarwinFootprint() : SampleManagedFallback();

    private static (long CurrentBytes, long PeakBytes) SampleManagedFallback() {
        long committed = GC.GetGCMemoryInfo().TotalCommittedBytes;
        return (committed, committed);
    }

    private static (long CurrentBytes, long PeakBytes) SampleDarwinFootprint() {
        int result = ProcPidRusage(Environment.ProcessId, RusageInfoV4, out RusageInfoV4Layout info);
        return result is 0
            ? ((long)info.PhysFootprint, (long)info.LifetimeMaxPhysFootprint)
            : SampleManagedFallback();
    }

    [LibraryImport("libSystem.B.dylib", EntryPoint = "proc_pid_rusage")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static partial int ProcPidRusage(int pid, int flavor, out RusageInfoV4Layout buffer);

    [StructLayout(LayoutKind.Explicit, Size = 296)]
    private readonly struct RusageInfoV4Layout {
        [FieldOffset(72)]
        public readonly ulong PhysFootprint;

        [FieldOffset(152)]
        public readonly ulong LifetimeMaxPhysFootprint;
    }
}
