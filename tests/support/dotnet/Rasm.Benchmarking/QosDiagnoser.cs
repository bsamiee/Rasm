using System.Collections.Generic;
using System.Diagnostics.Tracing;
using BenchmarkDotNet.Analysers;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;
using BenchmarkDotNet.Validators;
using ValidationError = BenchmarkDotNet.Validators.ValidationError;

namespace Rasm.Benchmarking;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class QosDiagnoser : IInProcessDiagnoser {
    public static QosDiagnoser Default { get; } = new();

    private QosDiagnoser() { }

    public IEnumerable<string> Ids => [nameof(QosDiagnoser)];

    public IEnumerable<IExporter> Exporters => [];

    public IEnumerable<IAnalyser> Analysers => [];

    public RunMode GetRunMode(BenchmarkCase benchmarkCase) => RunMode.NoOverhead;

    public ValueTask HandleAsync(HostSignal signal, DiagnoserActionParameters parameters, CancellationToken cancellationToken) => default;

    public IEnumerable<Metric> ProcessResults(DiagnoserResults results) => [];

    public void DisplayResults(ILogger logger) { }

    public IAsyncEnumerable<ValidationError> ValidateAsync(ValidationParameters validationParameters) => AsyncEnumerable.Empty<ValidationError>();

    public InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) => OperatingSystem.IsMacOS() ? new(typeof(QosHandler), serializedConfig: null) : default;

    public void DeserializeResults(BenchmarkCase benchmarkCase, string serializedResults) { }
}

public sealed class QosHandler : EngineListener, IInProcessDiagnoserHandler {
    private Fin<Unit> _applied = unit;

    public void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) {
        _ = signal switch {
            BenchmarkSignal.BeforeEngine => DarwinKernel.Interactive().Map(_ => Listen()).ThrowIfFail(),
            BenchmarkSignal.AfterEngine => Released(),
            _ => unit,
        };
        return ValueTask.CompletedTask;
    }

    public string SerializeResults() => string.Empty;

    protected override void OnEventWritten(EventWrittenEventArgs eventData) =>
        _applied = eventData.Opcode is EventOpcode.Start ? _applied.Bind(static _ => DarwinKernel.Interactive()) : _applied;

    private Unit Released() {
        _ = Mute();
        Dispose();
        return _applied.ThrowIfFail();
    }
}
