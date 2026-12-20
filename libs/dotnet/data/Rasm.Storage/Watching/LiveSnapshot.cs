using System.Threading.Channels;
using Rasm.Storage.Documents;
using Rasm.Traversals;

namespace Rasm.Storage.Watching;

public closed record LiveState {
    public sealed record Live : LiveState;

    public sealed record Reconnecting(Error Cause) : LiveState;

    public sealed record Failed(Error Cause) : LiveState;

    public sealed record Disposed : LiveState;
}

public sealed record KeyedSnapshot<T>(Seq<DocumentEntry<T>> Entries, HashMap<string, DocumentEntry<T>> ByKey, LiveState State) {
    public Option<DocumentEntry<T>> Find(string key) => ByKey.Find(key);

    public Option<Stored<T>> Value(string key) => ByKey.Find(key).Bind(static entry => entry.Present);
}

public sealed class LiveSnapshot<T> : IAsyncDisposable {
    private readonly Store _store;
    private readonly Operation<WatchSubscription> _subscribe;
    private readonly Operation<Seq<DocumentEntry<T>>> _list;
    private readonly Schedule _reconnect;
    private readonly Error _watchEnded;
    private readonly Atom<(long Applied, LiveState Feed, KeyedSnapshot<T> View)> _snapshot;
    private readonly Atom<long> _issued = Atom(0L);
    private readonly Lock _lifecycle = new();
    private readonly CancellationTokenSource _closing = new();
    private readonly Channel<Unit> _signals = Channel.CreateBounded<Unit>(new BoundedChannelOptions(1) {
        SingleReader = true,
        FullMode = BoundedChannelFullMode.DropWrite,
    });
    private readonly Action<KeyedSnapshot<T>> _raise = static _ => { };
    private readonly Event<KeyedSnapshot<T>> _changes;
    private Task? _run;
    private Task? _stopping;

    internal LiveSnapshot(Store store, string collection, Option<string> prefix, Operation<Seq<DocumentEntry<T>>> list,
        Schedule reconnect, Seq<DocumentEntry<T>> initial) {
        (_store, _subscribe, _list, _reconnect, _watchEnded) =
            (store, ChangeNotice.Subscribe(collection, prefix), list, reconnect, Fault.Of(StorageReason.Unavailable, collection));
        LiveState live = new LiveState.Live();
        _snapshot = Atom((Applied: 0L, Feed: live, View: new KeyedSnapshot<T>(initial, Indexed(initial), live)));
        _changes = new Event<KeyedSnapshot<T>>(ref _raise);
    }

    public IO<KeyedSnapshot<T>> Read => _snapshot.ValueIO.Map(static held => held.View);

    public IO<LiveState> State => Read.Map(static held => held.State);

    public Source<KeyedSnapshot<T>> Changed => new(_changes.Subscribe<IO>());

    public IO<KeyedSnapshot<T>> Refresh()
        => IO.liftVAsync(async env => {
            CancellationTokenSource linked;
            lock (_lifecycle) {
                if (_stopping is not null)
                    return Errors.Closed.Throw<KeyedSnapshot<T>>();

                linked = CancellationTokenSource.CreateLinkedTokenSource(env.Token, _closing.Token);
            }

            using (linked)
            using (EnvIO scope = EnvIO.New(token: linked.Token, syncContext: env.SyncContext))
                return await Load.RunAsync(scope).ConfigureAwait(false);
        });

    public ValueTask DisposeAsync() {
        lock (_lifecycle)
            return new(_stopping ??= StopAsync());
    }

    internal IO<LiveSnapshot<T>> Start(WatchSubscription initial)
        => IO.lift(env => {
            lock (_lifecycle) {
                ObjectDisposedException.ThrowIf(_stopping is not null, this);
                _run ??= Task.Run(() => RunAsync(initial, env), CancellationToken.None);
                return this;
            }
        });

    private async Task RunAsync(WatchSubscription initial, EnvIO env) {
        IO<Unit> watch = Monad.recur(
                value: true,
                first => first
                    ? IO.pure(initial).Using(Drain)
                        .IfFail(error => Recoverable(error)
                            ? IO.lift(() => Feed(new LiveState.Reconnecting(error))) >> IO.pure(Next.Loop<bool, Unit>(value: false))
                            : IO.fail<Next<bool, Unit>>(error))
                    : _store.Run(_subscribe)
                        .IfFail(error => Recoverable(error)
                            ? IO.lift(() => Feed(new LiveState.Reconnecting(error))) >> IO.fail<WatchSubscription>(error)
                            : IO.fail<WatchSubscription>(error))
                        .RetryWhile(_reconnect, Recoverable)
                        .Using(subscription => (IO.lift(Available) >> Drain(subscription))
                            .IfFail(error => Recoverable(error)
                                ? IO.lift(() => Feed(new LiveState.Reconnecting(error))) >> IO.pure(Next.Loop<bool, Unit>(value: false))
                                : IO.fail<Next<bool, Unit>>(error))))
            .As()
            .IfFail(error => StorageReason.IsCancelled(error) ? unitIO : IO.lift(() => Feed(new LiveState.Failed(error))));
        IO<Unit> refresh = Source.lift(_signals).ReduceIO(unit, (_, _) => Load.RetryWhile(_reconnect, Recoverable)
            .Map(static _ => Reduced.Continue(unit))
            .IfFail(static error => StorageReason.IsCancelled(error) ? IO.fail<Reduced<Unit>>(error) : IO.pure(Reduced.Continue(unit))));
        try {
            await Task.WhenAll(RunPumpAsync(watch), RunPumpAsync(refresh)).ConfigureAwait(false);
        } finally {
            await initial.DisposeAsync().ConfigureAwait(false);
        }

        async Task RunPumpAsync(IO<Unit> pump) {
            using EnvIO scope = EnvIO.New(token: _closing.Token, syncContext: env.SyncContext);
            try {
                _ = await pump.RunAsync(scope).ConfigureAwait(false);
            } catch (OperationCanceledException) when (_closing.IsCancellationRequested) {
            }
        }
    }

    private IO<Next<bool, Unit>> Drain(WatchSubscription subscription)
        => subscription.Notices.ReduceIO(unit, (_, _) => IO.lift(() => {
            _ = _signals.Writer.TryWrite(unit);
            return Reduced.Continue(unit);
        })).Bind(_ => IO.fail<Next<bool, Unit>>(_watchEnded));

    private IO<KeyedSnapshot<T>> Load
        => _issued.SwapIO(static issued => checked(issued + 1)).Bind(ticket => _store.Run(_list)
            .Map(entries => Publish(ticket, entries))
            .IfFail(error => StorageReason.IsCancelled(error)
                ? IO.fail<KeyedSnapshot<T>>(error)
                : IO.lift(() => Publish(ticket, error)) >> IO.fail<KeyedSnapshot<T>>(error)));

    private KeyedSnapshot<T> Publish(long ticket, Fin<Seq<DocumentEntry<T>>> result) {
        Fin<(Seq<DocumentEntry<T>> Entries, HashMap<string, DocumentEntry<T>> Index)> projected = result.Map(static entries => (entries, Indexed(entries)));
        lock (_lifecycle) {
            KeyedSnapshot<T> prior = _snapshot.Value.View;
            KeyedSnapshot<T> next = _snapshot.Swap(current => ticket <= current.Applied || current.Feed is LiveState.Disposed
                ? current
                : (ticket, current.Feed, projected.Match(
                    Succ: rows => new KeyedSnapshot<T>(rows.Entries, rows.Index, current.Feed),
                    Fail: error => current.View with { State = current.Feed is LiveState.Live ? new LiveState.Failed(error) : current.Feed }))).View;
            _ = ReferenceEquals(next, prior) ? unit : fun(_raise)(next);
            return next;
        }
    }

    private Unit Feed(LiveState state) {
        lock (_lifecycle) {
            KeyedSnapshot<T> next = _snapshot.Swap(current => current.Feed is LiveState.Disposed
                ? current
                : (current.Applied, state, current.View with { State = state })).View;
            return next.State is LiveState.Disposed ? unit : fun(_raise)(next);
        }
    }

    private Unit Available() {
        lock (_lifecycle)
            _ = _snapshot.Swap(static held => held.Feed is LiveState.Disposed ? held : (held.Applied, new LiveState.Live(), held.View));

        return ignore(_signals.Writer.TryWrite(unit));
    }

    private async Task StopAsync() {
        _ = Feed(new LiveState.Disposed());
        _ = _signals.Writer.TryComplete();
        using (_closing)
        using (_changes)
            await Task.WhenAll(_closing.CancelAsync(), _run ?? Task.CompletedTask).ConfigureAwait(false);
    }

    private static bool Recoverable(Error error) => !StorageReason.IsCancelled(error) && !StorageReason.IsPermanentError(error);

    private static HashMap<string, DocumentEntry<T>> Indexed(Seq<DocumentEntry<T>> entries)
        => entries.Fold(HashMap<string, DocumentEntry<T>>(), static (map, entry) => map.AddOrUpdate(entry.Key, entry));
}
