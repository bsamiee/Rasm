namespace Rasm.Storage.Watching;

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
