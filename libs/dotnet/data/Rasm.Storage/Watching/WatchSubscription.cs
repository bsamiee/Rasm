using System.ComponentModel;
using System.Threading.Channels;
using NodaTime;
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

    [Description("Reads now and again after each change the channel reports. A watch that ends is opened again as the schedule says")]
    public static IO<LiveView<T>> Live<T>(Store store, Operation<T> read, string channel, Option<string> prefix = default, Option<Schedule> reconnect = default)
        => IO.lift(() => store.Check(read)).Bind(_ => {
            (IO<T> load, IO<WatchSubscription> watch) = (store.Run(read), store.Run(Subscribe(channel, prefix)));
            return watch.Transferring(
                subscription => load.Bind(value => new LiveView<T>(store, value, load).Start(subscription, watch, reconnect)),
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
        return Open(channel, prefix, capacity,
            () => new NoticeBuffer<ChangeNotice>(capacity, static notice => notice with { Key = "", Kind = ChangeKind.Invalidated, Data = None }), Attach, static sink => sink.Notices);

        IO<IO<Unit>> Attach(NoticeBuffer<ChangeNotice> sink) => IO.lift(env => Launch(sink, env.SyncContext))
            .Transferring(
                pump => IO.liftAsync(env => pump.Ready.Task.WaitAsync(env.Token).ToUnit()).Map(_ => pump.Stop),
                static pump => pump.Stop);

        (TaskCompletionSource Ready, IO<Unit> Stop) Launch(NoticeBuffer<ChangeNotice> sink, SynchronizationContext? context) {
            CancellationTokenSource stopping = new();
            TaskCompletionSource ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
            Channel<Fin<Unit>> stopped = Channel.CreateBounded<Fin<Unit>>(1);
            _ = Task.Run(PumpAsync, CancellationToken.None);
            return (ready, IO.liftAsync(() => stopping.CancelAsync().ToUnit())
                .Ensuring(IO.liftVAsync(env => stopped.Reader.ReadAsync(env.Token)).Bind(static outcome => IO.lift(outcome)))
                .Ensuring(IO.lift(stopping.Dispose)));

            async Task PumpAsync() {
                IO<Unit> drain = open.Bind(source => IO.lift(() => ignore(ready.TrySetResult())) >>
                    source.ReduceIO(unit, (_, notice) => IO.lift(() => Reduced.Continue(notice.Matches(prefix, comparison) ? sink.Publish(notice) : unit))));
                Resources resources = new(parent: null);
                try {
                    Fin<Unit> outcome = await IO.liftVAsync(async () => {
                        using EnvIO scope = EnvIO.New(resources, stopping.Token, stopping, context);
                        return await drain.RunAsync(scope).ConfigureAwait(false);
                    }).RunSafeAsync().ConfigureAwait(false);
                    _ = outcome.IfFail(Report);
                } finally {
                    Fin<Unit> released = await ReleaseIn(resources, context, ReleaseTracked).RunSafeAsync().ConfigureAwait(false);
                    _ = released.IfFail(error => sink.Complete(error.ToException()));
                    _ = sink.Complete();
                    _ = stopped.Writer.TryWrite(released);
                    _ = stopped.Writer.TryComplete();
                }

                Unit Report(Error error) {
                    if (stopping.IsCancellationRequested && StorageReason.IsCancelled(error))
                        return ignore(ready.TrySetCanceled(stopping.Token));

                    _ = ready.TrySetException(error.ToException());
                    return sink.Complete(error.ToException());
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
