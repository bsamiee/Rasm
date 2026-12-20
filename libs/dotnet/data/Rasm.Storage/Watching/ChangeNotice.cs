using NodaTime;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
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
