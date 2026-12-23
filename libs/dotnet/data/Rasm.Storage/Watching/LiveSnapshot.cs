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

    public ValueTask DisposeAsync() => _feed.DisposeAsync();

    private static KeyedSnapshot<T> Project(((Seq<DocumentEntry<T>> Entries, HashMap<string, DocumentEntry<T>> ByKey) Value, LiveState State) held)
        => new(held.Value.Entries, held.Value.ByKey, held.State);

    private static (Seq<DocumentEntry<T>> Entries, HashMap<string, DocumentEntry<T>> ByKey) Indexed(Seq<DocumentEntry<T>> entries) {
        Seq<DocumentEntry<T>> strict = entries.Strict();
        return (strict, HashMap<string, DocumentEntry<T>>().AddOrUpdateRange(strict.Map(static entry => (entry.Key, entry))));
    }
}
