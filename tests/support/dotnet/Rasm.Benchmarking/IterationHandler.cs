using System.ComponentModel;
using System.Diagnostics.Tracing;
using System.Text.Json;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

[EditorBrowsable(EditorBrowsableState.Never)]
public abstract class IterationHandler<TMark> : EventListener, IInProcessDiagnoserHandler {
    private volatile EventSource? _engine;
    private Fin<(Option<TMark> Start, Seq<(TMark Start, TMark Stop, long Operations)> Closed)> _iterations = (None, []);
    private CaseReading _reading = new();

    private protected IterationHandler() { }

    // --- [MEASURING]

    private protected virtual ValueTask OpenAsync(CancellationToken cancellationToken) => ValueTask.CompletedTask;

    private protected abstract TMark Mark();

    private protected abstract ValueTask<CaseReading> ReadAsync(ImmutableArray<(TMark Start, TMark Stop, long Operations)> iterations, CancellationToken cancellationToken);

    // --- [SIGNALS]

    public virtual void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken)
        => signal switch {
            BenchmarkSignal.BeforeActualRun => StartAsync(cancellationToken),
            BenchmarkSignal.AfterActualRun => StopAsync(cancellationToken),
            _ => ValueTask.CompletedTask,
        };

    public string SerializeResults() => JsonSerializer.Serialize(_reading, ReadingJson.Default.CaseReading);

    private async ValueTask StartAsync(CancellationToken cancellationToken) {
        await OpenAsync(cancellationToken).ConfigureAwait(false);
        EnableEvents(_engine ?? throw new InvalidOperationException($"{EngineEventSource.SourceName} is unavailable, as this runtime has event sources off."), EventLevel.Informational);
    }

    private async ValueTask StopAsync(CancellationToken cancellationToken) {
        Dispose();
        _reading = await ReadAsync([.. _iterations.ThrowIfFail().Closed], cancellationToken).ConfigureAwait(false);
    }

    // --- [EVENTS]

    protected override void OnEventSourceCreated(EventSource eventSource) => _engine = eventSource as EngineEventSource ?? _engine;

    protected override void OnEventWritten(EventWrittenEventArgs eventData)
        => _iterations = eventData is { EventId: EngineEventSource.WorkloadActualStartEventId or EngineEventSource.WorkloadActualStopEventId, Payload: [long operations] }
            ? _iterations.Bind(held => Try.lift(Mark).Run().Map(mark => held.Start.Match(
                Some: start => (Option<TMark>.None, held.Closed.Add((start, mark, operations))),
                None: () => (Some(mark), held.Closed))))
            : _iterations;
}
