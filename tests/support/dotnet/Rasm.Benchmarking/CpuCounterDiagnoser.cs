using System.Diagnostics.Tracing;
using System.Globalization;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct CounterMark {
    internal int Thread { get; init; }
    internal LevelCounts Counts { get; init; }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class CpuCounterDiagnoser : CaseDiagnoser {
    public const string ProcessCounters = nameof(ProcessCounters);
    internal const double PerformanceFloor = 0.98d;

    private readonly Func<BenchmarkCase, bool> _processCounted;

    private CpuCounterDiagnoser(Func<BenchmarkCase, bool> processCounted) : base(nameof(CpuCounterDiagnoser)) => _processCounted = processCounted;

    public static CpuCounterDiagnoser Default { get; } = new(static benchmarkCase => benchmarkCase.Descriptor.HasCategory(ProcessCounters));

    internal static CpuCounterDiagnoser Dispatched { get; } = new(static _ => true);

    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) =>
        OperatingSystem.IsMacOS() ? new(typeof(CpuCounterHandler), _processCounted(benchmarkCase) ? ProcessCounters : null) : default;
}

public sealed class CpuCounterHandler : IterationHandler<CounterMark> {
    private bool _process;

    public override void Initialize(string? serializedConfig) => _process = serializedConfig is CpuCounterDiagnoser.ProcessCounters;

    protected override Fin<CounterMark> Mark(EventOpcode edge) =>
        (_process ? DarwinKernel.ProcessCounts() : DarwinKernel.ThreadCounts()).Map(static counts => new CounterMark { Thread = Environment.CurrentManagedThreadId, Counts = counts });

    private protected override ValueTask<CaseReading> ClosedAsync(Seq<(CounterMark Start, CounterMark Stop, long Operations)> windows, CancellationToken cancellationToken) =>
        ValueTask.FromResult(!_process && windows.Exists(static window => window.Start.Thread != window.Stop.Thread)
            ? throw new InvalidDataException("An actual iteration started and stopped on different threads, so its thread counters span two threads.")
            : Reading(windows.Map(static window => (Counts: window.Stop.Counts - window.Start.Counts, window.Operations))));

    private CaseReading Reading(Seq<(LevelCounts Counts, long Operations)> deltas) =>
        _process
            ? Counted(deltas)
            : deltas.Map(static delta => Share([delta.Counts])).Find(static share => share < CpuCounterDiagnoser.PerformanceFloor).Match(
                Some: static low => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture,
                    $"Benchmark thread ran {low:P1} of an iteration's cycles on performance cores, below the {CpuCounterDiagnoser.PerformanceFloor:P0} floor a single-threaded comparison needs.")),
                None: () => Counted(deltas));

    private static CaseReading Counted(Seq<(LevelCounts Counts, long Operations)> deltas) =>
        new CaseReading()
            .Sampled("instructions", deltas.Map(static delta => (double)delta.Counts.Total.Instructions / delta.Operations))
            .Sampled("cycles", deltas.Map(static delta => (double)delta.Counts.Total.Cycles / delta.Operations))
            .Placed("p_core_ratio", Share(deltas.Map(static delta => delta.Counts)));

    private static double Share(Seq<LevelCounts> deltas) =>
        deltas.Fold((Performance: 0UL, Total: 0UL), static (sum, delta) => (sum.Performance + delta.Performance.Cycles, sum.Total + delta.Total.Cycles)) switch {
            (_, 0UL) => 1d,
            var (performance, total) => (double)performance / total,
        };
}
