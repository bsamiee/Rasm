using Rasm.Storage.Serialization;

namespace Rasm.Storage.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class KeyValue {
    public static Operation<Option<(EncodedBytes Value, Revision Revision)>> Get(string keyspace, string key)
        => new(Replay.Idempotent, (target, _, _) => target.GetValue(keyspace, key));

    public static Operation<Option<(T Value, Revision Revision)>> Get<T>(string keyspace, string key, StoreCodec<T> codec)
        => Get(keyspace, key).MapFin(found => found
            .Traverse(held => codec.Decode(held.Value).Map(value => (Value: value, held.Revision)))
            .As());

    public static Operation<Revision> Set<T>(string keyspace, string key, T value, StoreCodec<T> codec, Option<Precondition> when = default,
        Option<NodaTime.Duration> expiry = default) => Set(keyspace, key, () => codec.Encode(value), when, expiry);

    public static Operation<Revision> Set(string keyspace, string key, EncodedBytes value, Option<Precondition> when = default, Option<NodaTime.Duration> expiry = default)
        => Set(keyspace, key, () => value, when, expiry);

    private static Operation<Revision> Set(string keyspace, string key, Func<Fin<EncodedBytes>> encode, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Precondition.Change(
            when,
            () => Fault.Unless(expiry.ForAll(static span => span > NodaTime.Duration.Zero), StorageReason.Invalid, (Key: key, Expiry: expiry)).Bind(_ => encode()),
            (target, bytes) => target.SetValue(keyspace, key, bytes, when, expiry));

    public static Operation<bool> Remove(string keyspace, string key, Option<Precondition> when = default) => Precondition.Delete(when, target => target.RemoveValue(keyspace, key, when));

    public static Operation<Seq<string>> Scan(string keyspace, Option<Page> page = default) => Page.Listed(page, (target, stated) => target.ScanValues(keyspace, stated));
}
