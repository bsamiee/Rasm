using System.ComponentModel;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Work of which the newest alone counts, such as moving a view. Each run cancels the one before it and starts once that has ended")]
public sealed class LatestWork {
    private sealed class Turn {
        internal CancellationTokenSource Cancellation { get; } = new();

        internal TaskCompletionSource Ended { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    }

    private readonly Atom<Option<Turn>> _running = Atom(Option<Turn>.None);

    public IO<T> Run<T>(IO<T> work)
        => IO.lift(() => {
            Option<Turn> prior = Canceled();
            Turn turn = new();
            _ = _running.Swap(_ => Some(turn));
            return (Turn: turn, Prior: prior);
        }).OnMainThread.Using(
            held => Over(held.Prior) >> (
                from caller in IO.env
                from linked in use(() => CancellationTokenSource.CreateLinkedTokenSource(caller.Token, held.Turn.Cancellation.Token))
                from scope in use(() => EnvIO.New(token: linked.Token, syncContext: caller.SyncContext))
                from value in (IO.lift(linked.Token.ThrowIfCancellationRequested) >> work).Scoped(Some(scope))
                select value).Bracket(),
            held => IO.lift(() => {
                _ = _running.Swap(running => running.Filter(turn => !ReferenceEquals(turn, held.Turn)));
                held.Turn.Cancellation.Dispose();
                _ = held.Turn.Ended.TrySetResult();
            }).OnMainThread);

    [Description("Cancels the work and answers once it has ended")]
    public IO<Unit> Stop() => IO.lift(Canceled).OnMainThread.Bind(Over);

    private Option<Turn> Canceled()
        => _running.Value.Map(static turn => {
            turn.Cancellation.Cancel();
            return turn;
        });

    private static IO<Unit> Over(Option<Turn> turn) => turn.Map(static held => Session.Waited(token => held.Ended.Task.WaitAsync(token).ToUnit())).IfNone(unitIO);
}
