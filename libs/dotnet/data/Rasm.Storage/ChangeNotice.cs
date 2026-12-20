using System.Threading.Channels;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Storage;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ChangeKind {
    Upserted,
    Deleted,
    Invalidated,
    Renamed,
    Channel,
}

// --- [MODELS] --------------------------------------------------------------------------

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

public sealed record ChangeNotice(string Channel, string Key, ChangeKind Kind, Option<string> Data, Instant At) {
    public bool Matches(Option<string> prefix, StringComparison comparison = StringComparison.Ordinal)
        => Kind is ChangeKind.Invalidated or ChangeKind.Channel || prefix.ForAll(stated => Key.StartsWith(stated, comparison));

    public static Operation<Source<ChangeNotice>> Watch(string channel, Option<string> prefix = default)
        => new(Replay.Idempotent, (target, scope, _) => Fault
            .Unless(scope.IsNone, StorageReason.Unsupported, (Channel: channel, Scope: scope))
            .Bind(_ => target.Watch(channel, prefix)));

    public static Operation<WatchSubscription> Subscribe(string channel, Option<string> prefix = default)
        => new(Replay.Idempotent, (target, scope, _) => Fault
            .Unless(scope.IsNone, StorageReason.Unsupported, (Channel: channel, Scope: scope))
            .Bind(_ => target.OpenWatch(channel, prefix)));

    public static Operation<Source<ChangeNotice>> Follow(string subscriber, Seq<string> channels)
        => new(Replay.Idempotent, (target, scope, _) => (
                Fault.Unless(scope.IsNone, StorageReason.Unsupported, (Subscriber: subscriber, Scope: scope)),
                Fault.Unless(!string.IsNullOrWhiteSpace(subscriber) && !channels.IsEmpty, StorageReason.Invalid, (Subscriber: subscriber, Channels: channels)))
            .Apply(static (_, _) => unit)
            .As()
            .Bind(_ => target.Follow(subscriber, channels)));

    public static Operation<Option<long>> Publish(string channel, string message) => Operation.Write(Replay.Atomic, target => target.Publish(channel, message));

    public static IO<LiveView<T>> Bind<T>(Store store, Operation<Seq<T>> read, string channel, Func<T, string> keyOf, Func<T, Operation<Unit>> write,
        Option<string> prefix = default)
        => IO.lift(store.Check(read)).Bind(_ => store.Run(Subscribe(channel, prefix)).Transferring(subscription => store.Run(read)
            .Bind(rows => new LiveView<T>(store, read, keyOf, write, rows, Some(subscription)).Watching(subscription.Notices))));

    public static IO<LiveSnapshot<T>> Snapshot<T>(Store store, string collection, StoreCodec<T> codec, Option<Page> page = default,
        Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default, Option<Schedule> reconnect = default) {
        Operation<Seq<DocumentEntry<T>>> list = Document.ListValues(collection, codec, page, maxSchemaVersion, minSchemaVersion);
        Option<string> prefix = page.Bind(static held => held.Prefix);
        return IO.lift(store.Check(list)).Bind(_ => store.Run(Subscribe(collection, prefix)).Transferring(subscription => store.Run(list)
            .Bind(initial => new LiveSnapshot<T>(store, collection, prefix, list,
                reconnect.IfNone(static () => Schedule.exponential(TimeSpan.FromMilliseconds(100)) | Schedule.maxDelay(TimeSpan.FromSeconds(5))), initial)
                .Start(subscription))));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class WatchSink {
    private readonly Lock _gate = new();
    private readonly Channel<Unit> _ready = Channel.CreateBounded<Unit>(new BoundedChannelOptions(1) {
        SingleReader = true,
        FullMode = BoundedChannelFullMode.DropWrite,
    });
    private readonly int _capacity;
    private readonly StringComparison _comparison;
    private Seq<ChangeNotice> _pending;
    private bool _completed;

    internal WatchSink(string channel, Option<string> prefix, int capacity, StringComparison comparison)
        => (ChannelName, Prefix, _capacity, _comparison) = (channel, prefix, capacity, comparison);

    public string ChannelName { get; }

    public Option<string> Prefix { get; }

    public void Publish(ChangeNotice notice) {
        lock (_gate) {
            if (_completed || !notice.Matches(Prefix, _comparison))
                return;

            _pending = _pending.Count >= _capacity
                ? [new ChangeNotice(ChannelName, "", ChangeKind.Invalidated, None, notice.At)]
                : _pending.Add(notice);
            _ = _ready.Writer.TryWrite(unit);
        }
    }

    public void Invalidate(Instant at) => Publish(new ChangeNotice(ChannelName, "", ChangeKind.Invalidated, None, at));

    public void Complete() => Finish(failure: null);

    public void Fail(Error error) => Finish(error.ToException());

    internal void Stop() {
        lock (_gate) {
            _pending = [];
            Finish(failure: null);
        }
    }

    internal Source<ChangeNotice> Notices => new(
        (from ready in Source.lift(_ready).runSource
         from pending in IO.lift(Take)
         select pending)
        .Filter(static pending => !pending.IsEmpty)
        .Bind(static pending => pending.FoldMap(Source.pure).runSource));

    private Seq<ChangeNotice> Take() {
        lock (_gate) {
            Seq<ChangeNotice> ready = _pending;
            _pending = [];
            return ready;
        }
    }

    private void Finish(Exception? failure) {
        lock (_gate) {
            _completed = true;
            _ = _ready.Writer.TryComplete(failure);
        }
    }
}

public sealed class WatchSubscription : IAsyncDisposable {
    private readonly WatchSink _sink;
    private readonly IO<Unit> _release;
    private readonly Lock _lifecycle = new();
    private int _claimed;
    private Task? _stopping;

    private WatchSubscription(WatchSink sink, IO<Unit> release) => (_sink, _release) = (sink, release);

    public string Channel => _sink.ChannelName;

    public Option<string> Prefix => _sink.Prefix;

    public Source<ChangeNotice> Notices => new(SourceT.liftIO<IO, WatchSubscription>(useAsync(IO.lift(Fin<WatchSubscription> () =>
            Interlocked.Exchange(ref _claimed, 1) is 0 ? this : Fault.Of(StorageReason.Taken, Channel))))
        .Bind(_ => _sink.Notices.runSource));

    public static IO<WatchSubscription> Start(string channel, Option<string> prefix, Func<WatchSink, IO<IO<Unit>>> attach, int capacity = 256,
        StringComparison comparison = StringComparison.Ordinal)
        => IO.lift(Fault.Unless(capacity >= 1, StorageReason.Invalid, (Channel: channel, Capacity: capacity)))
            .Bind(_ => IO.lift(() => new WatchSink(channel, prefix, capacity, comparison)))
            .Bind(sink => IO.env.Bind(env => IO.liftVAsync(() => attach(sink).BracketFail().RunAsync(env))
                .Bind(release => env.Token.IsCancellationRequested
                    ? release.Bind(static _ => IO.fail<WatchSubscription>(Errors.Cancelled))
                    : IO.pure(new WatchSubscription(sink, release)))
                .Uninterrupted));

    public static IO<WatchSubscription> FromSource(string channel, Option<string> prefix, IO<Source<ChangeNotice>> open, int capacity = 256,
        StringComparison comparison = StringComparison.Ordinal)
        => Start(channel, prefix, sink => IO.liftVAsync(async env => {
            CancellationTokenSource stopping = new();
            TaskCompletionSource ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
            SemaphoreSlim completed = new(initialCount: 0, maxCount: 1);
            _ = Task.Run(PumpAsync, CancellationToken.None);
            try {
                await ready.Task.WaitAsync(env.Token).ConfigureAwait(false);
                return IO.liftAsync(() => StopAsync().ToUnit());
            } catch {
                await StopAsync().ConfigureAwait(false);
                throw;
            }

            async Task PumpAsync() {
                IO<Unit> drain = open.Bind(source => IO.lift(() => ignore(ready.TrySetResult())) >> source.ReduceIO(unit, (_, notice) => IO.lift(() => {
                    sink.Publish(notice);
                    return Reduced.Continue(unit);
                })));
                IO<Unit> scoped = IO.liftVAsync(async () => {
                    using EnvIO scope = EnvIO.New(token: stopping.Token, syncContext: env.SyncContext);
                    return await drain.Bracket().RunAsync(scope).ConfigureAwait(false);
                });
                try {
                    _ = await scoped
                        .IfFail(error => stopping.IsCancellationRequested && StorageReason.IsCancelled(error)
                            ? IO.lift(() => ignore(ready.TrySetCanceled(stopping.Token)))
                            : IO.lift(() => {
                                _ = ready.TrySetException(error.ToException());
                                sink.Fail(error);
                            }))
                        .RunAsync(CancellationToken.None).ConfigureAwait(false);
                } finally {
                    sink.Complete();
                    _ = completed.Release();
                }
            }

            async Task StopAsync() {
                using (stopping)
                using (completed)
                    await Task.WhenAll(stopping.CancelAsync(), completed.WaitAsync(CancellationToken.None)).ConfigureAwait(false);
            }
        }), capacity, comparison);

    public ValueTask DisposeAsync() {
        lock (_lifecycle)
            return new(_stopping ??= StopAsync());
    }

    private async Task StopAsync() {
        _sink.Stop();
        _ = await _release.RunAsync(CancellationToken.None).ConfigureAwait(false);
    }
}

public sealed class LiveView<T> : IAsyncDisposable {

    // --- [STATE]

    private readonly Store _store;
    private readonly Operation<Seq<T>> _read;
    private readonly Func<T, string> _keyOf;
    private readonly Func<T, Operation<Unit>> _write;
    private readonly Option<WatchSubscription> _subscription;
    private readonly Atom<(long Ticket, Seq<T> Rows, LiveState State)> _view;
    private readonly Atom<long> _issued = Atom(0L);
    private readonly Lock _lifecycle = new();
    private readonly CancellationTokenSource _closing = new();
    private readonly Action<Unit> _raise = static _ => { };
    private readonly Event<Unit> _ticks;
    private Task? _watch;
    private Task? _stopping;

    internal LiveView(Store store, Operation<Seq<T>> read, Func<T, string> keyOf, Func<T, Operation<Unit>> write, Seq<T> rows,
        Option<WatchSubscription> subscription = default) {
        (_store, _read, _keyOf, _write, _subscription, _view) =
            (store, read, keyOf, write, subscription, Atom<(long Ticket, Seq<T> Rows, LiveState State)>((0L, rows, new LiveState.Live())));
        _ticks = new Event<Unit>(ref _raise);
    }

    // --- [READS]

    public IO<Seq<T>> Read => _view.ValueIO.Map(static held => held.Rows);

    public IO<LiveState> State => _view.ValueIO.Map(static held => held.State);

    public Source<Unit> Changed => new(_ticks.Subscribe<IO>());

    // --- [WRITES]

    public IO<Unit> Apply(Func<T, Fin<T>> change, Option<string> key = default)
        => from current in _view.ValueIO
           from _ in guard<Error>(current.State is not LiveState.Disposed, () => Errors.Closed)
           from edits in IO.lift(current.Rows.Traverse(row => Edit(row, change, key)).As())
           from written in _store.Run(edits.Somes().Traverse(_write).As())
           from held in Refreshed
           select held;

    private Fin<Option<T>> Edit(T row, Func<T, Fin<T>> change, Option<string> key)
        => key.ForAll(chosen => string.Equals(_keyOf(row), chosen, StringComparison.Ordinal)) ? change(row).Map(Some) : Option<T>.None;

    // --- [LIFECYCLE]

    public ValueTask DisposeAsync() {
        lock (_lifecycle)
            return new(_stopping ??= StopAsync());
    }

    private async Task StopAsync() {
        _ = _view.Swap(static held => (held.Ticket, held.Rows, new LiveState.Disposed()));
        using (_closing)
        using (_ticks) {
            await Task.WhenAll([
                _closing.CancelAsync(),
                _subscription.Match(Some: static held => held.DisposeAsync().AsTask(), None: static () => Task.CompletedTask),
                _watch ?? Task.CompletedTask,
            ]).ConfigureAwait(false);
        }
    }

    internal IO<LiveView<T>> Watching(Source<ChangeNotice> notices)
        => IO.lift(env => {
            lock (_lifecycle) {
                ObjectDisposedException.ThrowIf(_stopping is not null, this);
                _watch ??= Task.Run(() => WatchAsync(notices, env), CancellationToken.None);
                return this;
            }
        });

    private async Task WatchAsync(Source<ChangeNotice> notices, EnvIO env) {
        using CancellationTokenSource lifetime = CancellationTokenSource.CreateLinkedTokenSource(env.Token, _closing.Token);
        using EnvIO scope = EnvIO.New(token: lifetime.Token, syncContext: env.SyncContext);
        IO<Unit> refresh = notices.ReduceIO(unit, (_, _) => Refreshed
            .IfFail(error => StorageReason.IsCancelled(error) ? IO.fail<Unit>(error) : Failed(error))
            .Map(static held => Reduced.Continue(held)));
        _ = await (IO.liftVAsync(() => refresh.RunAsync(scope))
                | @catch(StorageReason.IsCancelled, static _ => unitIO))
            .IfFail(Failed)
            .RunAsync(CancellationToken.None).ConfigureAwait(false);
    }

    private IO<Unit> Refreshed
        => from ticket in _issued.SwapIO(static issued => checked(issued + 1))
           from rows in _store.Run(_read)
           from held in _view.SwapIO(current => current.Ticket >= ticket || current.State is LiveState.Disposed ? current : (ticket, rows, new LiveState.Live()))
           from raised in when(held.Ticket == ticket && held.State is not LiveState.Disposed, IO.lift(() => _raise(unit))).As()
           select raised;

    private IO<Unit> Failed(Error error)
        => _view.SwapIO(current => current.State is LiveState.Disposed ? current : (current.Ticket, current.Rows, new LiveState.Failed(error))).Map(static _ => unit);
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
