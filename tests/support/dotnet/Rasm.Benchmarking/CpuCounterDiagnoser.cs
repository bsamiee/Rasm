using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics.Tracing;
using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Running;
using BenchmarkDotNet.Validators;

namespace Rasm.Benchmarking;

// --- [CONSTANTS] -----------------------------------------------------------------------

public static class CpuCounterDiagnoser {
    public const string ProcessCounters = nameof(ProcessCounters);
    internal const double PerformanceFloor = 0.98d;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CpuCounterCollector(BenchHost host) : CaseDiagnoser(nameof(CpuCounterDiagnoser)) {
    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase)
        => (OperatingSystem.IsMacOS(), OperatingSystem.IsLinux()) switch {
            (true, _) => new(typeof(CpuCounterHandler),
                JsonSerializer.Serialize(host is BenchHost.Rhino || benchmarkCase.Descriptor.HasCategory(CpuCounterDiagnoser.ProcessCounters), ReadingJson.Default.Boolean)),
            (_, true) => new(typeof(PowercapHandler), serializedConfig: null),
            _ => default,
        };
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class CpuCounterHandler : IInProcessDiagnoserHandler, IDisposable {
    private readonly IterationRecorder<(int Thread, LevelCounts Counts)> _recorder;
    private bool _process;

    public CpuCounterHandler()
        => _recorder = new(
            () => (_process ? DarwinKernel.ProcessCounts() : DarwinKernel.ThreadCounts()).Map(static counts => (Environment.CurrentManagedThreadId, counts)),
            (windows, _) => ValueTask.FromResult(!_process && windows.Exists(static window => window.Start.Thread != window.Stop.Thread)
                ? throw new InvalidDataException("An actual iteration started and stopped on different threads, so its thread counters span two threads.")
                : windows.Map(static window => (Counts: window.Stop.Counts - window.Start.Counts, window.Operations)) switch {
                    var deltas when _process => Counted(deltas),
                    var deltas => deltas.Map(static delta => Share([delta.Counts])).Find(static share => share < CpuCounterDiagnoser.PerformanceFloor).Match(
                        Some: static low => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture,
                            $"Benchmark thread ran {low:P1} of an iteration's cycles on performance cores, below the {CpuCounterDiagnoser.PerformanceFloor:P0} floor a single-threaded comparison needs.")),
                        None: () => Counted(deltas)),
                }));

    public void Initialize(string? serializedConfig) => _process = JsonSerializer.Deserialize(serializedConfig ?? throw new InvalidDataException(), ReadingJson.Default.Boolean);

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken)
        => _recorder.HandleAsync(signal, cancellationToken);

    public string SerializeResults() => _recorder.SerializeResults();

    public void Dispose() => _recorder.Dispose();

    private static CaseReading Counted(Seq<(LevelCounts Counts, long Operations)> deltas)
        => deltas.Exists(static delta => delta.Counts.Total is { Cycles: 0 } or { Instructions: 0 })
            ? throw new InvalidDataException("Apple CPU counters did not advance during an actual iteration.")
            : (deltas.Exists(static delta => delta.Counts.Total.Energy > 0)
                ? new CaseReading().Sampled("energy_nj", deltas.Map(static delta => (double)delta.Counts.Total.Energy / delta.Operations))
                : new CaseReading())
            .Sampled("instructions", deltas.Map(static delta => (double)delta.Counts.Total.Instructions / delta.Operations))
            .Sampled("cycles", deltas.Map(static delta => (double)delta.Counts.Total.Cycles / delta.Operations))
            .Placed("p_core_ratio", Share(deltas.Map(static delta => delta.Counts)));

    private static double Share(Seq<LevelCounts> deltas)
        => deltas.Fold((Performance: 0UL, Total: 0UL), static (sum, delta) => (sum.Performance + delta.Performance.Cycles, sum.Total + delta.Total.Cycles)) switch {
            (_, 0UL) => 1d,
            var (performance, total) => (double)performance / total,
        };
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class PowercapHandler : IInProcessDiagnoserHandler, IDisposable {
    private readonly ImmutableArray<(string Energy, long Range)> _packages = [
        .. Try.lift(static () => Directory.GetDirectories("/sys/class/powercap")).Run().ToOption().ToSeq()
            .Bind(static paths => toSeq(paths)).Choose(static path => Try.lift(() => {
                string energy = Path.Join(path, "energy_uj");
                return (Name: File.ReadAllText(Path.Join(path, "name")), Energy: energy, Range: Read(Path.Join(path, "max_energy_range_uj")), Current: Read(energy));
            }).Run().ToOption().Filter(static meter => meter.Name.StartsWith("package-", StringComparison.Ordinal) && meter.Range > 0 && meter.Current >= 0)
                .Map(static meter => (meter.Energy, meter.Range))),
    ];
    private readonly IterationRecorder<ImmutableArray<long>> _recorder;

    public PowercapHandler()
        => _recorder = new(
            () => Try.lift(() => _packages.Select(static package => Read(package.Energy)).ToImmutableArray()).Run(),
            (windows, _) => ValueTask.FromResult(_packages.IsEmpty ? new CaseReading() : new CaseReading().Sampled("energy_nj", windows.Map(window =>
                1_000d * _packages.Index().Sum(meter => (window.Stop[meter.Index] - window.Start[meter.Index] + meter.Item.Range) % meter.Item.Range) / window.Operations))));

    public void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken)
        => _recorder.HandleAsync(signal, cancellationToken);

    public string SerializeResults() => _recorder.SerializeResults();

    public void Dispose() => _recorder.Dispose();

    private static long Read(string path) => long.Parse(File.ReadAllText(path), CultureInfo.InvariantCulture);
}

internal sealed class QosCollector : CaseDiagnoser {
    private QosCollector() : base(nameof(QosCollector)) { }

    internal static QosCollector Default { get; } = new();

    public override IEnumerable<IExporter> Exporters => [];

    public override IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => AsyncEnumerable.Empty<BenchmarkDotNet.Validators.ValidationError>();

    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase)
        => OperatingSystem.IsMacOS() ? new(typeof(QosHandler), serializedConfig: null) : default;

    public override void DeserializeResults(BenchmarkCase benchmarkCase, string serializedResults) { }
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class QosHandler : IInProcessDiagnoserHandler, IDisposable {
    private readonly EngineListener _listener;
    private Fin<Unit> _applied = unit;

    public QosHandler()
        => _listener = new EngineListener(written => _applied = written.Opcode is EventOpcode.Start ? _applied.Bind(static _ => DarwinKernel.Interactive()) : _applied);

    public void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) {
        _ = signal switch {
            BenchmarkSignal.BeforeEngine => DarwinKernel.Interactive().Map(_ => _listener.Listen()).ThrowIfFail(),
            BenchmarkSignal.AfterEngine => Released(),
            _ => unit,
        };
        return ValueTask.CompletedTask;
    }

    public string SerializeResults() => "";

    public void Dispose() => _listener.Dispose();

    private Unit Released() {
        _ = _listener.Mute();
        Dispose();
        return _applied.ThrowIfFail();
    }
}
