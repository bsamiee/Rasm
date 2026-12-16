using System.Collections.Generic;
using System.Diagnostics.Tracing;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Running;
using BenchmarkDotNet.Validators;

namespace Rasm.Benchmarking;

internal sealed class QosDiagnoser : CaseDiagnoser {
    public static QosDiagnoser Default { get; } = new();

    public override IEnumerable<IExporter> Exporters => [];

    public override IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => AsyncEnumerable.Empty<BenchmarkDotNet.Validators.ValidationError>();

    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) => OperatingSystem.IsMacOS() ? new(typeof(QosHandler), serializedConfig: null) : default;

    public override void DeserializeResults(BenchmarkCase benchmarkCase, string serializedResults) { }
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

    public string SerializeResults() => "";

    protected override void OnEventWritten(EventWrittenEventArgs eventData)
        => _applied = eventData.Opcode is EventOpcode.Start ? _applied.Bind(static _ => DarwinKernel.Interactive()) : _applied;

    private Unit Released() {
        _ = Mute();
        Dispose();
        return _applied.ThrowIfFail();
    }
}
