using System.Diagnostics.Tracing;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;

namespace Rasm.Benchmarking;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class IterationHandler<TMark> : EngineListener, IInProcessDiagnoserHandler {
    private Fin<(TMark Mark, long Operations)> _open = Error.New("WorkloadActualStop arrived before any WorkloadActualStart.");
    private Fin<Seq<(TMark Start, TMark Stop, long Operations)>> _windows = Seq<(TMark, TMark, long)>();
    private CaseReading _reading = CaseReading.Empty;

    // --- [LIFECYCLE]

    public virtual void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) =>
        signal switch {
            BenchmarkSignal.BeforeActualRun => Opening(cancellationToken),
            BenchmarkSignal.AfterActualRun => Closing(cancellationToken),
            BenchmarkSignal.AfterEngine => Released(),
            _ => ValueTask.CompletedTask,
        };

    public string SerializeResults() => _reading.Encode();

    private protected virtual ValueTask Opened(CancellationToken cancellationToken) => ValueTask.CompletedTask;

    private protected abstract ValueTask<CaseReading> Closed(Seq<(TMark Start, TMark Stop, long Operations)> windows, CancellationToken cancellationToken);

    private async ValueTask Opening(CancellationToken cancellationToken) {
        await Opened(cancellationToken).ConfigureAwait(false);
        _ = Engine.IsSome
            ? Listen()
            : throw new InvalidOperationException($"{EngineEventSource.SourceName} is unavailable, so iteration windows cannot be read; macOS apps need EnableDiagnostics.");
    }

    private async ValueTask Closing(CancellationToken cancellationToken) {
        _ = Mute();
        _reading = await Closed(_windows.ThrowIfFail(), cancellationToken).ConfigureAwait(false);
    }

    private ValueTask Released() {
        Dispose();
        return ValueTask.CompletedTask;
    }

    // --- [ITERATIONS]

    protected abstract Fin<TMark> Mark(EventOpcode edge);

    protected override void OnEventWritten(EventWrittenEventArgs eventData) =>
        (_open, _windows) = (eventData.EventId, eventData.Payload) switch {
            (EngineEventSource.WorkloadActualStartEventId, [long operations]) =>
                (Mark(EventOpcode.Start).Map(mark => (mark, operations)), _windows),
            (EngineEventSource.WorkloadActualStopEventId, _) =>
                (_open, from stop in Mark(EventOpcode.Stop)
                        from windows in _windows
                        from open in _open
                        select windows.Add((open.Mark, stop, open.Operations))),
            _ => (_open, _windows),
        };
}
