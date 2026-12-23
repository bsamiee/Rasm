namespace Rasm.Storage.Watching;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class LiveView<T> : IAsyncDisposable {
    private readonly Store _store;
    private readonly Func<T, string> _keyOf;
    private readonly Func<T, Operation<Unit>> _write;
    private readonly LiveFeed<Seq<T>> _feed;

    internal LiveView(Store store, IO<Seq<T>> read, Func<T, string> keyOf, Func<T, Operation<Unit>> write, Seq<T> rows) {
        (_store, _keyOf, _write) = (store, keyOf, write);
        _feed = new(rows.Strict(), read.Map(static loaded => loaded.Strict()));
    }

    public IO<Seq<T>> Read => _feed.Read.Map(static held => held.Value);

    public IO<LiveState> State => _feed.Read.Map(static held => held.State);

    public Source<Unit> Changed => _feed.Changed.Map(static _ => unit);

    public IO<Seq<T>> Refresh() => _feed.Refresh().Map(static held => held.Value);

    public IO<Unit> Apply(Func<T, Fin<T>> change, Option<string> key = default)
        => _feed.Within(
            from current in Read
            from edits in IO.lift(() => current.Filter(row => key.ForAll(chosen => string.Equals(_keyOf(row), chosen, StringComparison.Ordinal)))
                .Traverse(row => change(row)).As())
            from written in _store.Run(Operation.Traverse(edits, _write))
            from refreshed in _feed.Reload
            select unit);

    internal IO<LiveView<T>> Start(WatchSubscription initial) => _feed.Start(this, initial);

    public ValueTask DisposeAsync() => _feed.DisposeAsync();
}
