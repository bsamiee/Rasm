using System.Threading.Channels;
using Rasm.Traversals;

namespace Rasm.Storage.Watching;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class LiveFeed<T> : IAsyncDisposable {
    private sealed record Snapshot(T Value, LiveState State, LiveState Connection, long Generation, long Applied) {
        internal (T Value, LiveState State) View => (Value, State);

        internal Snapshot Apply(long generation, long ticket, Fin<T> outcome)
            => State is LiveState.Disposed || generation != Generation || ticket <= Applied ? this : this with {
                Value = outcome.IfFail(_ => Value),
                State = outcome.Match(
                    Succ: _ => Connection,
                    Fail: error => Connection is LiveState.Live ? new LiveState.Failed(error) : Connection),
                Applied = ticket,
            };
    }

    private readonly Lock _gate = new();
    private readonly CancellationTokenSource _closing = new();
    private readonly Channel<Unit> _signals = Channel.CreateBounded<Unit>(new BoundedChannelOptions(1) {
        SingleReader = true,
        FullMode = BoundedChannelFullMode.DropWrite,
    });
    private readonly Action<(T Value, LiveState State)> _raise = static _ => { };
    private readonly Event<(T Value, LiveState State)> _changes;
    private readonly IO<T> _load;
    private Snapshot _snapshot;
    private long _issued;
    private int _active;
    private TaskCompletionSource? _drained;
    private Task? _pump;
    private Task? _stopping;

    internal LiveFeed(T initial, IO<T> load) {
        LiveState state = new LiveState.Live();
        (_snapshot, _load) = (new(initial, state, state, 0, 0), load);
        _changes = new(ref _raise);
    }

    internal IO<(T Value, LiveState State)> Read => IO.lift(() => {
        lock (_gate)
            return _snapshot.View;
    });

    internal Source<(T Value, LiveState State)> Changed => new(SourceT.liftIO<IO, Source<(T Value, LiveState State)>>(Subscribe()).Bind(static source => source.runSource));

    internal IO<Source<(T Value, LiveState State)>> Subscribe()
        => IO.liftVAsync(env => {
            lock (_gate)
                return _snapshot.State is LiveState.Disposed
                    ? ValueTask.FromResult(Source.empty<(T Value, LiveState State)>())
                    : _changes.Subscribe().RunAsync(env);
        });

    internal IO<(T Value, LiveState State)> Refresh() => Within(Reload);

    internal IO<(T Value, LiveState State)> Reload
        => IO.token.Bind(token => IO.lift(Begin).Bind(ticket => _load.Map(value => Publish(ticket, value, token))
            .IfFail(error => (token.IsCancellationRequested || StorageReason.IsCancelled(error) ? unitIO : IO.lift(() => ignore(Publish(ticket, error, token)))) >>
                IO.fail<(T Value, LiveState State)>(error))));

    internal IO<TResult> Within<TResult>(IO<TResult> body)
        => IO.liftVAsync(async env => {
            CancellationTokenSource linked;
            lock (_gate) {
                ObjectDisposedException.ThrowIf(_snapshot.State is LiveState.Disposed, this);
                linked = CancellationTokenSource.CreateLinkedTokenSource(env.Token, _closing.Token);
                _active++;
            }

            try {
                using (linked)
                using (EnvIO local = EnvIO.New(env.Resources, linked.Token, linked, env.SyncContext))
                    return await body.RunAsync(local).ConfigureAwait(false);
            } finally {
                lock (_gate)
                    _ = --_active is 0 && _drained?.TrySetResult() is true;
            }
        });

    internal IO<TResult> Start<TResult>(TResult result, WatchSubscription initial, Option<IO<WatchSubscription>> reconnect = default, Option<Schedule> schedule = default)
        => IO.lift(env => {
            lock (_gate) {
                ObjectDisposedException.ThrowIf(_snapshot.State is LiveState.Disposed, this);
                SynchronizationContext? context = env.SyncContext;
                _pump ??= Task.Run(() => RunAsync(initial, reconnect, schedule, context), CancellationToken.None);
                return result;
            }
        });

    private Task RunAsync(WatchSubscription initial, Option<IO<WatchSubscription>> reconnect, Option<Schedule> schedule, SynchronizationContext? context) {
        Schedule retry = schedule.IfNone(static () => Schedule.exponential(TimeSpan.FromMilliseconds(100)) | Schedule.maxDelay(TimeSpan.FromSeconds(5)));
        IO<Unit> watch = Scoped(Drain(initial).IfFail(Disconnected<Unit>)).Ensuring(initial.Close)
            .IfFail(error => (Recoverable(error) ? reconnect : None).Match(
                Some: open => Scoped(open.IfFail(Disconnected<WatchSubscription>).Using(
                        subscription => IO.lift(Attached) >> Drain(subscription).IfFail(Disconnected<Unit>),
                        static subscription => subscription.Close)
                    .RetryWhile(retry, Recoverable)),
                None: () => IO.fail<Unit>(error)))
            .IfFail(error => _closing.IsCancellationRequested
                ? Ended(error)
                : IO.lift(() => Transition(new LiveState.Failed(error))));
        IO<(T Value, LiveState State)> reload = reconnect.IsSome ? Reload.RetryWhile(retry, CanRetryRefresh) : Reload;
        IO<Unit> refresh = NoticeBuffer<Unit>.Read(_signals.Reader).ReduceIO(unit, (_, _) => reload
            .Map(static _ => Reduced.Continue(unit))
            .IfFail(static error => StorageReason.ContainsCancellation(error) ? IO.fail<Reduced<Unit>>(error) : IO.pure(Reduced.Continue(unit))));
        ReadOnlySpan<Task> listening = [
            watch.Ensuring(IO.lift(() => ignore(_signals.Writer.TryComplete()))).RunAsync(CancellationToken.None).AsTask(),
            Scoped(refresh).IfFail(Ended).RunAsync(CancellationToken.None).AsTask(),
        ];
        return Task.WhenAll(listening);

        IO<TResult> Disconnected<TResult>(Error error)
            => (reconnect.IsSome && Recoverable(error) ? IO.lift(() => Transition(new LiveState.Reconnecting(error))) : unitIO) >> IO.fail<TResult>(error);
        IO<Unit> Scoped(IO<Unit> body) => IO.liftVAsync(async () => {
            using EnvIO scope = EnvIO.New(token: _closing.Token, source: _closing, syncContext: context);
            return await body.RunAsync(scope).ConfigureAwait(false);
        });

        IO<Unit> Ended(Error error) => _closing.IsCancellationRequested && StorageReason.IsCancelled(error) ? unitIO : IO.fail<Unit>(error);
    }

    private bool CanRetryRefresh(Error error) {
        lock (_gate)
            return _snapshot.Connection is LiveState.Live && Recoverable(error);
    }

    private IO<Unit> Drain(WatchSubscription subscription)
        => subscription.Notices.ReduceIO(unit, (_, _) => IO.lift(() => {
            _ = _signals.Writer.TryWrite(unit);
            return Reduced.Continue(unit);
        })) >> IO.fail<Unit>(Fault.Of(StorageReason.Unavailable, (subscription.ChannelName, subscription.Prefix)));

    private (long Generation, long Ticket) Begin() {
        lock (_gate)
            return (_snapshot.Generation, ++_issued);
    }

    private (T Value, LiveState State) Publish((long Generation, long Ticket) ticket, Fin<T> outcome, CancellationToken token) {
        lock (_gate) {
            token.ThrowIfCancellationRequested();
            Snapshot next = _snapshot.Apply(ticket.Generation, ticket.Ticket, outcome);
            _ = ReferenceEquals(next, _snapshot) ? unit : Set(next);
            return _snapshot.View;
        }
    }

    private Unit Transition(LiveState state) {
        lock (_gate)
            return _snapshot.State is LiveState.Disposed ? unit : Set(_snapshot with {
                Generation = _snapshot.Generation + 1,
                State = state,
                Connection = state,
            });
    }

    private Unit Attached() {
        lock (_gate) {
            if (_snapshot.State is LiveState.Disposed)
                return unit;

            _snapshot = _snapshot with { Generation = _snapshot.Generation + 1, Connection = new LiveState.Live() };
            return ignore(_signals.Writer.TryWrite(unit));
        }
    }

    private Unit Set(Snapshot next) {
        _snapshot = next;
        return fun(_raise)(next.View);
    }

    public ValueTask DisposeAsync() {
        lock (_gate)
            return new(_stopping ??= StopAsync());
    }

    private async Task StopAsync() {
        _ = Transition(new LiveState.Disposed());
        _ = _signals.Writer.TryComplete();
        Task drained = _active is 0 ? Task.CompletedTask : (_drained = new(TaskCreationOptions.RunContinuationsAsynchronously)).Task;
        using (_closing)
        using (_changes)
            await Task.WhenAll(_closing.CancelAsync(), _pump ?? Task.CompletedTask, drained).ConfigureAwait(false);
    }

    private static bool Recoverable(Error error) => !StorageReason.ContainsCancellation(error) && !StorageReason.IsPermanentError(error);
}
