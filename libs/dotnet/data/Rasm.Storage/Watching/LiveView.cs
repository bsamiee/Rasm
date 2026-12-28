using System.ComponentModel;
using System.Threading.Channels;
using Rasm.Traversals;

namespace Rasm.Storage.Watching;

// --- [TYPES] ---------------------------------------------------------------------------

public enum LiveState {
    Live,
    Reconnecting,
    Failed,
    Disposed,
}

public sealed record LiveReading<T>(T Value, LiveState State = LiveState.Live, Option<Error> Cause = default);

[Description("A reading of a store that is read again after each change, also the changes of other machines. It keeps the last value while the store is away")]
public sealed class LiveView<T> : IAsyncDisposable {
    private sealed record Snapshot(LiveReading<T> Shown, LiveState Connection = LiveState.Live, Option<Error> Cause = default, long Generation = 0, long Applied = 0) {
        internal Snapshot Apply(long generation, long ticket, Fin<T> outcome)
            => Shown.State is LiveState.Disposed || generation != Generation || ticket <= Applied ? this : this with {
                Shown = outcome.Match(
                    Succ: value => new LiveReading<T>(value, Connection, Cause),
                    Fail: error => Connection is LiveState.Live
                        ? Shown with { State = LiveState.Failed, Cause = Some(error) }
                        : Shown with { State = Connection, Cause = Cause }),
                Applied = ticket,
            };
    }

    private readonly Lock _gate = new();
    private readonly CancellationTokenSource _closing = new();
    private readonly Channel<Unit> _signals = Channel.CreateBounded<Unit>(new BoundedChannelOptions(1) {
        SingleReader = true,
        FullMode = BoundedChannelFullMode.DropWrite,
    });
    private readonly Action<LiveReading<T>> _raise = static _ => { };
    private readonly Event<LiveReading<T>> _changes;
    private readonly Store _store;
    private readonly IO<T> _load;
    private Snapshot _snapshot;
    private long _issued;
    private int _active;
    private TaskCompletionSource? _drained;
    private Task? _pump;
    private Task? _stopping;

    internal LiveView(Store store, T initial, IO<T> load) {
        (_store, _snapshot, _load) = (store, new(new LiveReading<T>(initial)), load);
        _changes = new(ref _raise);
    }

    // --- [READS]

    public IO<LiveReading<T>> Read => IO.lift(() => {
        lock (_gate)
            return _snapshot.Shown;
    });

    public Source<LiveReading<T>> Changed => new(SourceT.liftIO<IO, Source<LiveReading<T>>>(Subscribe()).Bind(static source => source.runSource));

    [Description("Listens from now on, where the changes of a source begin once it is read")]
    public IO<Source<LiveReading<T>>> Subscribe()
        => IO.liftVAsync(env => {
            lock (_gate)
                return _snapshot.Shown.State is LiveState.Disposed
                    ? ValueTask.FromResult(Source.empty<LiveReading<T>>())
                    : _changes.Subscribe().RunAsync(env);
        });

    public IO<LiveReading<T>> Refresh() => Within(Reload);

    [Description("Runs the writes the current value asks for as one, then reads again")]
    public IO<Unit> Apply(Func<T, Fin<Operation<Unit>>> change)
        => Within(
            from current in Read
            from edit in IO.lift(() => change(current.Value))
            from written in _store.Run(edit)
            from refreshed in Reload
            select unit);

    // --- [LOADS]

    private IO<LiveReading<T>> Reload
        => IO.token.Bind(token => IO.lift(Begin).Bind(ticket => _load.Map(value => Publish(ticket, value, token))
            .IfFail(error => (token.IsCancellationRequested || StorageReason.IsCancelled(error) ? unitIO : IO.lift(() => ignore(Publish(ticket, error, token)))) >>
                IO.fail<LiveReading<T>>(error))));

    private IO<TResult> Within<TResult>(IO<TResult> body)
        => IO.liftVAsync(async env => {
            CancellationTokenSource linked;
            lock (_gate) {
                ObjectDisposedException.ThrowIf(_snapshot.Shown.State is LiveState.Disposed, this);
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

    // --- [CONNECTION]

    internal IO<LiveView<T>> Start(WatchSubscription initial, IO<WatchSubscription> reconnect, Option<Schedule> schedule = default)
        => IO.lift(env => {
            lock (_gate) {
                ObjectDisposedException.ThrowIf(_snapshot.Shown.State is LiveState.Disposed, this);
                SynchronizationContext? context = env.SyncContext;
                _pump ??= Task.Run(() => RunAsync(initial, reconnect, schedule, context), CancellationToken.None);
                return this;
            }
        });

    private Task RunAsync(WatchSubscription initial, IO<WatchSubscription> reconnect, Option<Schedule> schedule, SynchronizationContext? context) {
        Schedule retry = schedule.IfNone(static () => Schedule.exponential(TimeSpan.FromMilliseconds(100)) | Schedule.maxDelay(TimeSpan.FromSeconds(5)));
        IO<Unit> watch = Scoped(Drain(initial).IfFail(Disconnected<Unit>)).Ensuring(initial.Close)
            .IfFail(error => Recoverable(error)
                ? Scoped(reconnect.IfFail(Disconnected<WatchSubscription>).Using(
                        subscription => IO.lift(Attached) >> Drain(subscription).IfFail(Disconnected<Unit>),
                        static subscription => subscription.Close)
                    .RetryWhile(retry, Recoverable))
                : IO.fail<Unit>(error))
            .IfFail(error => _closing.IsCancellationRequested
                ? Ended(error)
                : IO.lift(() => Transition(LiveState.Failed, error)));
        IO<Unit> refresh = NoticeBuffer<Unit>.Read(_signals.Reader).ReduceIO(unit, (_, _) => Reload.RetryWhile(retry, CanRetryRefresh)
            .Map(static _ => Reduced.Continue(unit))
            .IfFail(static error => StorageReason.ContainsCancellation(error) ? IO.fail<Reduced<Unit>>(error) : IO.pure(Reduced.Continue(unit))));
        ReadOnlySpan<Task> listening = [
            watch.Ensuring(IO.lift(() => ignore(_signals.Writer.TryComplete()))).RunAsync(CancellationToken.None).AsTask(),
            Scoped(refresh).IfFail(Ended).RunAsync(CancellationToken.None).AsTask(),
        ];
        return Task.WhenAll(listening);

        IO<TResult> Disconnected<TResult>(Error error)
            => (Recoverable(error) ? IO.lift(() => Transition(LiveState.Reconnecting, error)) : unitIO) >> IO.fail<TResult>(error);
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

    private static bool Recoverable(Error error) => !StorageReason.ContainsCancellation(error) && !StorageReason.IsPermanentError(error);

    private IO<Unit> Drain(WatchSubscription subscription)
        => subscription.Notices.ReduceIO(unit, (_, _) => IO.lift(() => {
            _ = _signals.Writer.TryWrite(unit);
            return Reduced.Continue(unit);
        })) >> IO.fail<Unit>(Fault.Of(StorageReason.Unavailable, (subscription.ChannelName, subscription.Prefix)));

    private (long Generation, long Ticket) Begin() {
        lock (_gate)
            return (_snapshot.Generation, ++_issued);
    }

    private LiveReading<T> Publish((long Generation, long Ticket) ticket, Fin<T> outcome, CancellationToken token) {
        lock (_gate) {
            token.ThrowIfCancellationRequested();
            Snapshot next = _snapshot.Apply(ticket.Generation, ticket.Ticket, outcome);
            _ = ReferenceEquals(next, _snapshot) ? unit : Set(next);
            return _snapshot.Shown;
        }
    }

    private Unit Transition(LiveState state, Option<Error> cause = default) {
        lock (_gate)
            return _snapshot.Shown.State is LiveState.Disposed ? unit : Set(_snapshot with {
                Generation = _snapshot.Generation + 1,
                Shown = _snapshot.Shown with { State = state, Cause = cause },
                Connection = state,
                Cause = cause,
            });
    }

    private Unit Attached() {
        lock (_gate) {
            if (_snapshot.Shown.State is LiveState.Disposed)
                return unit;

            _snapshot = _snapshot with { Generation = _snapshot.Generation + 1, Connection = LiveState.Live, Cause = None };
            return ignore(_signals.Writer.TryWrite(unit));
        }
    }

    private Unit Set(Snapshot next) {
        _snapshot = next;
        return fun(_raise)(next.Shown);
    }

    public ValueTask DisposeAsync() {
        lock (_gate)
            return new(_stopping ??= StopAsync());
    }

    private async Task StopAsync() {
        _ = Transition(LiveState.Disposed);
        _ = _signals.Writer.TryComplete();
        Task drained = _active is 0 ? Task.CompletedTask : (_drained = new(TaskCreationOptions.RunContinuationsAsynchronously)).Task;
        using (_closing)
        using (_changes)
            await Task.WhenAll(_closing.CancelAsync(), _pump ?? Task.CompletedTask, drained).ConfigureAwait(false);
    }
}
