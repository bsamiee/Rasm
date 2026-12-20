using System.Threading.Channels;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Storage.Watching;

internal sealed class NoticeBuffer<T>(int capacity, Func<T, T> overflow) : IDisposable {
    private readonly Lock _gate = new();
    private readonly Channel<Unit> _ready = Channel.CreateBounded<Unit>(new BoundedChannelOptions(1) {
        SingleReader = true,
        FullMode = BoundedChannelFullMode.DropWrite,
    });
    private Seq<T> _pending;
    private bool _completed;

    internal Source<T> Notices => new(Source.lift(_ready).runSource
        .Bind(_ => SourceT.liftIO<IO, Seq<T>>(IO.lift(Take)))
        .Bind(static pending => pending.FoldMap(Source.pure).runSource));

    internal Unit Publish(T item, bool replace = false) {
        lock (_gate) {
            _ = _completed ? unit : Signal(replace || _pending.Count >= capacity ? [overflow(item)] : _pending.Add(item));
            return unit;
        }
    }

    internal Unit Complete(Exception? failure = null) {
        lock (_gate) {
            _completed = true;
            return ignore(_ready.Writer.TryComplete(failure));
        }
    }

    public void Dispose() {
        lock (_gate) {
            _pending = [];
            _ = Complete();
        }
    }

    private Unit Signal(Seq<T> pending) {
        _pending = pending;
        return ignore(_ready.Writer.TryWrite(unit));
    }

    private Seq<T> Take() {
        lock (_gate) {
            Seq<T> pending = _pending;
            _pending = [];
            return pending;
        }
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

    public void Dispose() => _buffer.Dispose();

    internal Source<ChangeNotice> Notices => _buffer.Notices;

    private ChangeNotice Invalidated(Instant at) => new(ChannelName, "", ChangeKind.Invalidated, None, at);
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

    public static IO<WatchSubscription> FromEvents<T>(string channel, Option<string> prefix, Func<Action<Option<T>>, IO<IO<Unit>>> attach,
        Func<Option<T>, IO<ChangeNotice>> decode, int capacity = 256, StringComparison comparison = StringComparison.Ordinal)
        => FromSource(channel, prefix,
            from pending in use(() => new NoticeBuffer<Option<T>>(capacity, static _ => None))
            from _ in use(attach(item => ignore(pending.Publish(item, replace: item.IsNone))), static release => release)
            select new Source<ChangeNotice>(from item in pending.Notices.runSource
                                            from notice in decode(item)
                                            select notice),
            capacity, comparison);

    public static IO<WatchSubscription> FromSource(string channel, Option<string> prefix, IO<Source<ChangeNotice>> open, int capacity = 256,
        StringComparison comparison = StringComparison.Ordinal)
        => Start(channel, prefix, sink => IO.liftVAsync(async env => {
            CancellationTokenSource stopping = new();
            TaskCompletionSource ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
            SemaphoreSlim finished = new(initialCount: 0, maxCount: 1);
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
                    _ = finished.Release();
                }
            }

            async Task StopAsync() {
                using (stopping)
                using (finished)
                    await Task.WhenAll(stopping.CancelAsync(), finished.WaitAsync(CancellationToken.None)).ConfigureAwait(false);
            }
        }), capacity, comparison);

    public ValueTask DisposeAsync() {
        lock (_lifecycle)
            return new(_stopping ??= StopAsync());
    }

    private async Task StopAsync() {
        _sink.Dispose();
        _ = await _release.RunAsync(CancellationToken.None).ConfigureAwait(false);
    }
}
