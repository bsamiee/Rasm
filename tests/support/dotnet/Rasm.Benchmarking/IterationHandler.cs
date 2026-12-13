using System.Diagnostics.Tracing;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;

namespace Rasm.Benchmarking;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class IterationHandler<TMark> : EngineListener, IInProcessDiagnoserHandler {
    private Fin<(Option<(TMark Mark, long Operations)> Open, Seq<(TMark Start, TMark Stop, long Operations)> Windows)> _iterations = (None, []);
    private CaseReading _reading = new();

    // --- [LIFECYCLE]

    public virtual void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken)
        => signal switch {
            BenchmarkSignal.BeforeActualRun => OpeningAsync(cancellationToken),
            BenchmarkSignal.AfterActualRun => ClosingAsync(cancellationToken),
            BenchmarkSignal.AfterEngine => ReleasedAsync(),
            _ => ValueTask.CompletedTask,
        };

    public string SerializeResults() => _reading.Encode();

    private protected virtual ValueTask OpenedAsync(CancellationToken cancellationToken) => ValueTask.CompletedTask;

    private protected abstract ValueTask<CaseReading> ClosedAsync(Seq<(TMark Start, TMark Stop, long Operations)> windows, CancellationToken cancellationToken);

    private async ValueTask OpeningAsync(CancellationToken cancellationToken) {
        await OpenedAsync(cancellationToken).ConfigureAwait(false);
        _ = Engine.IsSome
            ? Listen()
            : throw new InvalidOperationException($"{EngineEventSource.SourceName} is unavailable, so iteration windows cannot be read; macOS apps need EnableDiagnostics.");
    }

    private async ValueTask ClosingAsync(CancellationToken cancellationToken) {
        _ = Mute();
        _reading = await ClosedAsync(_iterations.ThrowIfFail() switch {
            { Open.IsSome: true } => throw new InvalidDataException("The actual stage ended with an unfinished iteration."),
            { Windows.IsEmpty: true } => throw new InvalidDataException("The actual stage emitted no iteration windows."),
            { Windows: var windows } => windows,
        }, cancellationToken).ConfigureAwait(false);
    }

    private ValueTask ReleasedAsync() {
        Dispose();
        return ValueTask.CompletedTask;
    }

    // --- [ITERATIONS]

    protected abstract Fin<TMark> Mark();

    protected override void OnEventWritten(EventWrittenEventArgs eventData)
        => _iterations = (eventData.EventId, eventData.Payload) switch {
            (EngineEventSource.WorkloadActualStartEventId, [long operations]) when operations > 0L =>
                _iterations.Bind(held => held.Open.IsSome
                    ? Error.New("An iteration started before the preceding iteration stopped.")
                    : Mark().Map(mark => (Some((mark, operations)), held.Windows))),
            (EngineEventSource.WorkloadActualStopEventId, [long operations]) when operations > 0L =>
                _iterations.Bind(held => held.Open.Match(
                    Some: open => open.Operations == operations
                        ? Mark().Map(mark => (Option<(TMark, long)>.None, held.Windows.Add((open.Mark, mark, operations))))
                        : Error.New("The actual iteration started and stopped with different operation counts."),
                    None: static () => Error.New("An iteration stopped without a matching start."))),
            (EngineEventSource.WorkloadActualStartEventId or EngineEventSource.WorkloadActualStopEventId, _) =>
                _iterations.IsFail ? _iterations : Error.New("An actual iteration event supplied no positive operation count."),
            _ => _iterations,
        };
}
