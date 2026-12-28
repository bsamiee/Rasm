using System.Threading.Channels;
using NodaTime;
using Rasm.Storage.Documents;
using Rasm.Traversals;

namespace Rasm.Storage.Watching;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ChangeKind {
    Upserted,
    Deleted,
    Invalidated,
    Renamed,
    Channel,
}

public sealed record ChangeNotice(string Channel, string Key, ChangeKind Kind, Option<string> Data, Instant At) {
    public bool Matches(Option<string> prefix, StringComparison comparison = StringComparison.Ordinal)
        => Kind is ChangeKind.Invalidated or ChangeKind.Channel || prefix.ForAll(stated => Key.StartsWith(stated, comparison));

    public static Operation<Source<ChangeNotice>> Watch(string channel, Option<string> prefix = default)
        => new(Replay.Idempotent, (target, scope, _) => Fault
            .Unless(scope.IsNone, StorageReason.Unsupported, (Channel: channel, Scope: scope))
            .Bind(_ => target.OpenWatch(channel, prefix))
            .Map(static plan => Execution.Direct(IO.pure(new Source<ChangeNotice>(SourceT
                .liftIO<IO, WatchSubscription>(useAsync(plan.Run()))
                .Bind(static subscription => subscription.Notices.runSource))))));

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
        => Observe(store, read, channel, prefix, (subscription, load, rows) => new LiveView<T>(store, load, keyOf, write, rows).Start(subscription));

    public static IO<LiveSnapshot<T>> Snapshot<T>(Store store, DocumentSet<T> documents, Option<Page> page = default, Option<Schedule> reconnect = default)
        => Observe(store, documents.ListValues(page), documents.Name, page.Bind(static held => held.Prefix),
            (subscription, load, rows) => new LiveSnapshot<T>(rows, load).Start(subscription, store.Run(Subscribe(documents.Name, subscription.Prefix)), reconnect));

    private static IO<TResult> Observe<T, TResult>(Store store, Operation<T> read, string channel, Option<string> prefix,
        Func<WatchSubscription, IO<T>, T, IO<TResult>> start) => IO.lift(() => store.Check(read)).Bind(_ => {
            IO<T> load = store.Run(read);
            return store.Run(Subscribe(channel, prefix)).Transferring(
                subscription => load.Bind(rows => start(subscription, load, rows)),
                static subscription => subscription.Close);
        });
}

internal sealed class NoticeBuffer<T>(int capacity, Func<T, T> overflow) : IDisposable {
    private sealed record UntilClosed : TransducerM<IO, Option<T>, T> {
        public override ReducerM<IO, Option<T>, TState> Reduce<TState>(ReducerM<IO, T, TState> reducer)
            => (state, item) => item.Match(Some: value => reducer(state, value), None: () => Reduced.DoneIO(state));
    }

    private readonly Lock _gate = new();
    private readonly Channel<T> _pending = Channel.CreateBounded<T>(capacity);
    private bool _completed;

    internal Source<T> Notices => Read(_pending.Reader);

    internal static Source<T> Read(ChannelReader<T> reader) {
        return new Source<Option<T>>(SourceT.foreverM(IO.liftVAsync(ReadAsync))).Transform(new UntilClosed());

        async ValueTask<Option<T>> ReadAsync(EnvIO scope) {
            while (await reader.WaitToReadAsync(scope.Token).ConfigureAwait(false))
                if (reader.TryRead(out T? item))
                    return Some(item);

            return None;
        }
    }

    internal Unit Publish(T item, bool replace = false) {
        lock (_gate)
            return _completed || (!replace && _pending.Writer.TryWrite(item)) ? unit : Resync(item);
    }

    private Unit Resync(T item) {
        Drain();
        return ignore(_pending.Writer.TryWrite(overflow(item)));
    }

    private void Drain() {
        while (_pending.Reader.TryRead(out _)) {
        }
    }

    internal Unit Complete(Exception? failure = null) {
        lock (_gate) {
            _completed = true;
            return ignore(_pending.Writer.TryComplete(failure));
        }
    }

    public void Dispose() {
        _ = Complete();
        Drain();
    }
}

public sealed class WatchSink : IDisposable {
    private readonly NoticeBuffer<ChangeNotice> _buffer;
    private readonly StringComparison _comparison;

    internal WatchSink(string channel, Option<string> prefix, int capacity, StringComparison comparison) {
        (ChannelName, Prefix, _comparison) = (channel, prefix, comparison);
        _buffer = new(capacity, notice => Invalidated(notice.At));
    }

    public string ChannelName { get; }

    public Option<string> Prefix { get; }

    public void Publish(ChangeNotice notice) => ignore(notice.Matches(Prefix, _comparison) ? _buffer.Publish(notice) : unit);

    public void Invalidate(Instant at) => Publish(Invalidated(at));

    public void Complete() => ignore(_buffer.Complete());

    public void Fail(Error error) => ignore(_buffer.Complete(error.ToException()));

    internal Source<ChangeNotice> Notices => _buffer.Notices;

    private ChangeNotice Invalidated(Instant at) => new(ChannelName, "", ChangeKind.Invalidated, None, at);

    public void Dispose() => _buffer.Dispose();
}

public sealed class WatchSubscription : IAsyncDisposable {
    private readonly Lock _gate = new();
    private int _claimed;
    private Task<Unit>? _stopping;

    private WatchSubscription(string channel, Option<string> prefix, Source<ChangeNotice> notices, IO<Unit> release)
        => (ChannelName, Prefix, Stream, Release) = (channel, prefix, notices, release);

    public string ChannelName { get; }

    public Option<string> Prefix { get; }

    private Source<ChangeNotice> Stream { get; }

    private IO<Unit> Release { get; }

    public Source<ChangeNotice> Notices => new(SourceT.liftIO<IO, Source<ChangeNotice>>(IO.lift(Fin<Source<ChangeNotice>> () =>
            Interlocked.Exchange(ref _claimed, 1) is 0 ? Stream : Fault.Of(StorageReason.Taken, ChannelName)))
        .Bind(static source => source.runSource));

    public static IO<WatchSubscription> Start(string channel, Option<string> prefix, Func<WatchSink, IO<IO<Unit>>> attach, int capacity = 256,
        StringComparison comparison = StringComparison.Ordinal)
        => Open(channel, prefix, capacity, () => new WatchSink(channel, prefix, capacity, comparison), attach, static sink => sink.Notices);

    public static IO<WatchSubscription> FromEvents<T>(string channel, Option<string> prefix, Func<Action<Option<T>>, IO<IO<Unit>>> attach,
        Func<Option<T>, IO<ChangeNotice>> decode, int capacity = 256, StringComparison comparison = StringComparison.Ordinal)
        => Open(channel, prefix, capacity, () => new NoticeBuffer<Option<T>>(capacity, static _ => None),
            pending => attach(item => ignore(pending.Publish(item, replace: item.IsNone))),
            pending => new Source<ChangeNotice>(from item in pending.Notices.runSource
                                                from notice in decode(item)
                                                select notice).Filter(notice => notice.Matches(prefix, comparison)));

    private static IO<WatchSubscription> Open<T>(
        string channel, Option<string> prefix, int capacity, Func<T> buffer, Func<T, IO<IO<Unit>>> attach, Func<T, Source<ChangeNotice>> notices)
        where T : IDisposable {
        return IO.lift(Fault.Unless(capacity >= 1, StorageReason.Invalid, (Channel: channel, Capacity: capacity))).Bind(_ =>
            IO.env.Bind(caller => IO.lift(buffer).Transferring(
                owned => IO.lift(() => new Resources(parent: null)).Transferring(
                    resources => Registered(owned, resources, caller),
                    resources => ReleaseIn(resources, caller.SyncContext, ReleaseTracked)),
                static owned => IO.lift(owned.Dispose)).Uninterrupted));

        IO<WatchSubscription> Registered(T owned, Resources resources, EnvIO caller)
            => IO.liftVAsync(async () => {
                using EnvIO scope = EnvIO.New(resources, caller.Token, caller.Source, caller.SyncContext);
                return await attach(owned).RunAsync(scope).ConfigureAwait(false);
            }).Transferring(
                detach => IO.lift(() => {
                    caller.Token.ThrowIfCancellationRequested();
                    return new WatchSubscription(channel, prefix, notices(owned),
                        IO.lift(owned.Dispose).Ensuring(ReleaseIn(resources, caller.SyncContext, detach.Ensuring(ReleaseTracked))));
                }),
                detach => ReleaseIn(resources, caller.SyncContext, detach));
    }

    private static IO<Unit> ReleaseTracked => IO.lift(static scope => scope.Resources.DisposeU(scope));

    private static IO<Unit> ReleaseIn(Resources resources, SynchronizationContext? context, IO<Unit> detach)
        => IO.liftVAsync(async () => {
            using EnvIO scope = EnvIO.New(resources, token: CancellationToken.None, syncContext: context);
            return await detach.RunAsync(scope).ConfigureAwait(false);
        });

    public static IO<WatchSubscription> FromSource(string channel, Option<string> prefix, IO<Source<ChangeNotice>> open, int capacity = 256,
        StringComparison comparison = StringComparison.Ordinal) {
        return Start(channel, prefix, Attach, capacity, comparison);

        IO<IO<Unit>> Attach(WatchSink sink) => IO.lift(env => Launch(sink, env.SyncContext))
            .Transferring(
                pump => IO.liftAsync(env => pump.Ready.Task.WaitAsync(env.Token).ToUnit()).Map(_ => pump.Stop),
                static pump => pump.Stop);

        (TaskCompletionSource Ready, IO<Unit> Stop) Launch(WatchSink sink, SynchronizationContext? context) {
            CancellationTokenSource stopping = new();
            TaskCompletionSource ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
            Channel<Fin<Unit>> stopped = Channel.CreateBounded<Fin<Unit>>(1);
            _ = Task.Run(PumpAsync, CancellationToken.None);
            return (ready, IO.liftAsync(() => stopping.CancelAsync().ToUnit())
                .Ensuring(IO.liftVAsync(env => stopped.Reader.ReadAsync(env.Token)).Bind(static outcome => IO.lift(outcome)))
                .Ensuring(IO.lift(stopping.Dispose)));

            async Task PumpAsync() {
                IO<Unit> drain = open.Bind(source => IO.lift(() => ignore(ready.TrySetResult())) >>
                    source.ReduceIO(unit, (_, notice) => IO.lift(() => {
                        sink.Publish(notice);
                        return Reduced.Continue(unit);
                    })));
                Resources resources = new(parent: null);
                try {
                    Fin<Unit> outcome = await IO.liftVAsync(async () => {
                        using EnvIO scope = EnvIO.New(resources, stopping.Token, stopping, context);
                        return await drain.RunAsync(scope).ConfigureAwait(false);
                    }).RunSafeAsync().ConfigureAwait(false);
                    _ = outcome.IfFail(Report);
                } finally {
                    Fin<Unit> released = await ReleaseIn(resources, context, ReleaseTracked).RunSafeAsync().ConfigureAwait(false);
                    _ = released.IfFail(error => {
                        sink.Fail(error);
                        return unit;
                    });
                    sink.Complete();
                    _ = stopped.Writer.TryWrite(released);
                    _ = stopped.Writer.TryComplete();
                }

                Unit Report(Error error) {
                    if (stopping.IsCancellationRequested && StorageReason.IsCancelled(error))
                        return ignore(ready.TrySetCanceled(stopping.Token));

                    _ = ready.TrySetException(error.ToException());
                    sink.Fail(error);
                    return unit;
                }
            }
        }
    }

    internal IO<Unit> Close => IO.liftVAsync(env => {
        lock (_gate)
            return new ValueTask<Unit>(_stopping ??= Task.Run(() => Release.RunAsync(env).AsTask(), CancellationToken.None));
    }).Uninterrupted;

    public ValueTask DisposeAsync() => new(Close.RunAsync(CancellationToken.None).AsTask());
}
