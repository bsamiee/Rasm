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

// --- [MODELS] --------------------------------------------------------------------------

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
