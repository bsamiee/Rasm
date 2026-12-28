using Rasm.Storage.Documents;

namespace Rasm.Storage.Watching;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record LiveState {
    public sealed record Live : LiveState;

    public sealed record Reconnecting(Error Cause) : LiveState;

    public sealed record Failed(Error Cause) : LiveState;

    public sealed record Disposed : LiveState;
}

public sealed record KeyedSnapshot<T>(Seq<DocumentEntry<T>> Entries, HashMap<string, DocumentEntry<T>> ByKey, LiveState State) {
    public Option<DocumentEntry<T>> Find(string key) => ByKey.Find(key);

    public Option<Stored<T>> Value(string key) => Find(key).Bind(static entry => entry.Present);
}

public sealed class LiveSnapshot<T> : IAsyncDisposable {
    private readonly LiveFeed<(Seq<DocumentEntry<T>> Entries, HashMap<string, DocumentEntry<T>> ByKey)> _feed;

    internal LiveSnapshot(Seq<DocumentEntry<T>> initial, IO<Seq<DocumentEntry<T>>> load)
        => _feed = new(Indexed(initial), load.Map(Indexed));

    public IO<KeyedSnapshot<T>> Read => _feed.Read.Map(Project);

    public IO<LiveState> State => _feed.Read.Map(static held => held.State);

    public Source<KeyedSnapshot<T>> Changed => _feed.Changed.Map(Project);

    public IO<Source<KeyedSnapshot<T>>> Subscribe() => _feed.Subscribe().Map(static source => source.Map(Project));

    public IO<KeyedSnapshot<T>> Refresh() => _feed.Refresh().Map(Project);

    internal IO<LiveSnapshot<T>> Start(WatchSubscription initial, IO<WatchSubscription> subscribe, Option<Schedule> reconnect)
        => _feed.Start(this, initial, Some(subscribe), reconnect);

    private static KeyedSnapshot<T> Project(((Seq<DocumentEntry<T>> Entries, HashMap<string, DocumentEntry<T>> ByKey) Value, LiveState State) held)
        => new(held.Value.Entries, held.Value.ByKey, held.State);

    private static (Seq<DocumentEntry<T>> Entries, HashMap<string, DocumentEntry<T>> ByKey) Indexed(Seq<DocumentEntry<T>> entries) {
        Seq<DocumentEntry<T>> strict = entries.Strict();
        return (strict, HashMap<string, DocumentEntry<T>>().AddOrUpdateRange(strict.Map(static entry => (entry.Key, entry))));
    }

    public ValueTask DisposeAsync() => _feed.DisposeAsync();
}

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
