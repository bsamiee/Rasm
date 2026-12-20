using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Envelope<T, TRaw> {
    public sealed record Decoded(T Value) : Envelope<T, TRaw>;

    public sealed record Absent : Envelope<T, TRaw>;

    public sealed record Newer(TRaw Raw) : Envelope<T, TRaw>;

    public Option<T> Present
        => this switch {
            Decoded { Value: var value } => Some(value),
            Absent or Newer => None,
        };
}

public sealed record Stored<T>(string Key, T Value, Revision Revision, Instant UpdatedAt, long ByteCount, Option<int> SchemaVersion) {
    internal Stored<TResult> WithValue<TResult>(TResult value) => new(Key, value, Revision, UpdatedAt, ByteCount, SchemaVersion);
}

public closed record DocumentEntry<T> {
    public sealed record Decoded(Stored<T> Stored) : DocumentEntry<T>;

    public sealed record Newer(Stored<EncodedBytes> Raw) : DocumentEntry<T>;

    public sealed record Older(Stored<EncodedBytes> Raw) : DocumentEntry<T>;

    public sealed record Corrupt(Stored<Unit> Metadata, Error Error) : DocumentEntry<T>;

    public sealed record Missing(string MissingKey) : DocumentEntry<T>;

    public string Key
        => this switch {
            Decoded { Stored: var stored } => stored.Key,
            Newer { Raw: var raw } => raw.Key,
            Older { Raw: var raw } => raw.Key,
            Corrupt { Metadata: var metadata } => metadata.Key,
            Missing { MissingKey: var key } => key,
        };

    public Option<Stored<T>> Present
        => this switch {
            Decoded { Stored: var stored } => Some(stored),
            Newer or Older or Corrupt or Missing => None,
        };
}

public closed record UpdateOutcome<T> {
    public sealed record Updated(T Value, Revision Revision) : UpdateOutcome<T>;

    public sealed record Incompatible(Stored<EncodedBytes> Raw) : UpdateOutcome<T>;

    public sealed record Conflicted(Stored<T> Remote, MergeOutcome<T>.Conflicted Conflict) : UpdateOutcome<T>;
}

public static partial class Document {

    // --- [OPERATIONS]

    public static Fin<Envelope<T, TRaw>> Decode<T, TRaw>(TRaw raw, Func<TRaw, Fin<T>> decode, Option<int> version, Option<int> maximum, Option<int> minimum = default)
        => ValidRange(minimum, maximum).Bind(_ => version switch {
            _ when version.Exists(stored => maximum.Exists(limit => stored > limit)) => new Envelope<T, TRaw>.Newer(raw),
            _ when version.Exists(stored => minimum.Exists(limit => stored < limit)) => new Envelope<T, TRaw>.Absent(),
            _ => decode(raw).Map<Envelope<T, TRaw>>(static value => new Envelope<T, TRaw>.Decoded(value)),
        });

    public static Fin<DocumentEntry<T>> Interpret<T>(Stored<EncodedBytes> stored, StoreCodec<T> codec,
        Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default)
        => ValidRange(minSchemaVersion, maxSchemaVersion).Map(_ => InterpretValid(stored, codec, maxSchemaVersion, minSchemaVersion));

    public static Operation<Option<Stored<EncodedBytes>>> Get(string collection, string key)
        => new(Replay.Idempotent, (target, _, _) => target.GetDocument(collection, key));

    public static Operation<Envelope<Stored<T>, Stored<EncodedBytes>>> Get<T>(string collection, string key, StoreCodec<T> codec,
        Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default)
        => Read(collection, key, codec, maxSchemaVersion, minSchemaVersion).MapFin(static Fin<Envelope<Stored<T>, Stored<EncodedBytes>>> (entry) => entry switch {
            DocumentEntry<T>.Decoded { Stored: var value } => new Envelope<Stored<T>, Stored<EncodedBytes>>.Decoded(value),
            DocumentEntry<T>.Newer { Raw: var raw } => new Envelope<Stored<T>, Stored<EncodedBytes>>.Newer(raw),
            DocumentEntry<T>.Corrupt { Error: var error } => error,
            DocumentEntry<T>.Missing or DocumentEntry<T>.Older => new Envelope<Stored<T>, Stored<EncodedBytes>>.Absent(),
        });

    public static Operation<DocumentEntry<T>> Read<T>(string collection, string key, StoreCodec<T> codec,
        Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default)
        => ValidRange(minSchemaVersion, maxSchemaVersion)
            .Reading((target, _) => target.GetDocument(collection, key).Then(found => IO.pure(found.Match(
                Some: stored => InterpretValid(stored, codec, maxSchemaVersion, minSchemaVersion),
                None: () => new DocumentEntry<T>.Missing(key)))));

    public static Operation<Revision> Put<T>(string collection, string key, T value, StoreCodec<T> codec, Option<Precondition> when = default, Option<int> schemaVersion = default)
        => Precondition.Change(when, () => codec.Encode(value), (target, content) => target.PutDocument(collection, key, content, schemaVersion, when), document: true);

    public static Operation<Revision> Put(string collection, string key, EncodedBytes content, Option<Precondition> when = default, Option<int> schemaVersion = default)
        => Precondition.Change<EncodedBytes, Revision>(when, () => content, (target, bytes) => target.PutDocument(collection, key, bytes, schemaVersion, when), document: true);

    public static Operation<bool> Delete(string collection, string key, Option<Precondition> when = default)
        => Precondition.Delete(when, target => target.DeleteDocument(collection, key, when), document: true);

    public static Operation<Seq<Stored<Unit>>> List(string collection, Option<Page> page = default) => Page.Listed(page, (target, stated) => target.ListDocuments(collection, stated));

    public static Operation<Seq<Stored<EncodedBytes>>> ListValues(string collection, Option<Page> page = default)
        => Page.Listed(page, (target, stated) => target.ListDocumentValues(collection, stated));

    public static Operation<Seq<DocumentEntry<T>>> ListValues<T>(string collection, StoreCodec<T> codec, Option<Page> page = default,
        Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default)
        => (page.IfNone(static () => new Page()).Validated(), ValidRange(minSchemaVersion, maxSchemaVersion))
            .Apply(static (valid, _) => valid)
            .As()
            .Reading((target, stated) => target.ListDocumentValues(collection, stated)
                .Then(rows => IO.pure(rows.Map(stored => InterpretValid(stored, codec, maxSchemaVersion, minSchemaVersion)).Strict())));

    public static IO<UpdateOutcome<T>> Update<T>(Store store, string collection, string key, StoreCodec<T> codec, Func<Option<T>, Fin<T>> edit,
        Option<int> schemaVersion = default, Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default, int maxAttempts = 8) {
        IO<Next<int, UpdateOutcome<T>>> Change(int attempt, Option<T> current, Precondition condition, Option<int> version)
            => IO.lift(edit(current)).Bind(value => store.Run(Put(collection, key, value, codec, Some(condition), version))
                .Map(revision => Next.Done<int, UpdateOutcome<T>>(new UpdateOutcome<T>.Updated(value, revision)))
                .IfFail(error => attempt < maxAttempts && IsCasContention(error)
                    ? IO.pure(Next.Loop<int, UpdateOutcome<T>>(attempt + 1))
                    : IO.fail<Next<int, UpdateOutcome<T>>>(error)));

        return IO.lift((Fault.Unless(maxAttempts >= 1, StorageReason.Invalid, (Collection: collection, Key: key, MaxAttempts: maxAttempts)),
                ValidRange(minSchemaVersion, maxSchemaVersion)).Apply(static (_, _) => unit).As())
            .Bind(_ => Monad.recur(1, attempt => store.Run(Read(collection, key, codec, maxSchemaVersion, minSchemaVersion)).Bind(entry => entry switch {
                DocumentEntry<T>.Newer { Raw: var raw } => IO.pure(Next.Done<int, UpdateOutcome<T>>(new UpdateOutcome<T>.Incompatible(raw))),
                DocumentEntry<T>.Older { Raw: var raw } => IO.pure(Next.Done<int, UpdateOutcome<T>>(new UpdateOutcome<T>.Incompatible(raw))),
                DocumentEntry<T>.Corrupt { Error: var error } => IO.fail<Next<int, UpdateOutcome<T>>>(error),
                DocumentEntry<T>.Missing => Change(attempt, None, new Precondition.Absent(), schemaVersion),
                DocumentEntry<T>.Decoded { Stored: var current } => Change(attempt, Some(current.Value), new Precondition.Matching(current.Revision), schemaVersion || current.SchemaVersion),
            })).As());
    }

    public static IO<UpdateOutcome<T>> Update<T>(Store store, string collection, Stored<T> ancestor, T local, StoreCodec<T> codec, JsonTypeInfo<T> info,
        Seq<KeyRule<T>> keyRules = default, Option<int> schemaVersion = default, Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default, int maxAttempts = 8)
        => IO.lift((Fault.Unless(maxAttempts >= 1, StorageReason.Invalid, (Collection: collection, ancestor.Key, MaxAttempts: maxAttempts)),
                ValidRange(minSchemaVersion, maxSchemaVersion)).Apply(static (_, _) => unit).As())
            .Bind(_ => Monad.recur<IO, (int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>(
                (1, local, ancestor.Revision, ancestor.SchemaVersion),
                state => store.Run(Put(collection, ancestor.Key, state.Candidate, codec, Some<Precondition>(new Precondition.Matching(state.Expected)), schemaVersion || state.Version))
                    .Map(revision => Next.Done<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>(new UpdateOutcome<T>.Updated(state.Candidate, revision)))
                    .IfFail(error => state.Attempt >= maxAttempts || !IsCasContention(error)
                        ? IO.fail<Next<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>>(error)
                        : store.Run(Read(collection, ancestor.Key, codec, maxSchemaVersion, minSchemaVersion)).Bind(entry => entry switch {
                            DocumentEntry<T>.Newer { Raw: var raw }
                                => IO.pure(Next.Done<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>(new UpdateOutcome<T>.Incompatible(raw))),
                            DocumentEntry<T>.Older { Raw: var raw }
                                => IO.pure(Next.Done<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>(new UpdateOutcome<T>.Incompatible(raw))),
                            DocumentEntry<T>.Corrupt { Error: var corrupt }
                                => IO.fail<Next<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>>(corrupt),
                            DocumentEntry<T>.Missing
                                => IO.fail<Next<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>>(
                                    Fault.Of(StorageReason.NotFound, (Collection: collection, ancestor.Key))),
                            DocumentEntry<T>.Decoded { Stored: var remote }
                                => IO.lift(Merge(ancestor.Value, local, remote.Value, info, keyRules)).Map(outcome => outcome switch {
                                    MergeOutcome<T>.Merged { Value: var merged }
                                        => Next.Loop<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>(
                                            (state.Attempt + 1, merged, remote.Revision, remote.SchemaVersion)),
                                    MergeOutcome<T>.Conflicted conflict
                                        => Next.Done<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>(
                                            new UpdateOutcome<T>.Conflicted(remote, conflict)),
                                }),
                        }))).As());

    private static Fin<Unit> ValidRange(Option<int> minimum, Option<int> maximum)
        => Fault.Unless(
            !minimum.Exists(low => maximum.Exists(high => low > high)),
            StorageReason.Invalid,
            (MinSchemaVersion: minimum, MaxSchemaVersion: maximum));

    private static bool IsCasContention(Error error)
        => StorageReason.All(error, static reason => reason == StorageReason.Conflict || reason == StorageReason.Taken || reason == StorageReason.NotFound || reason == StorageReason.Contended);

    private static DocumentEntry<T> InterpretValid<T>(Stored<EncodedBytes> stored, StoreCodec<T> codec,
        Option<int> maxSchemaVersion, Option<int> minSchemaVersion)
        => stored.SchemaVersion switch {
            _ when stored.SchemaVersion.Exists(version => maxSchemaVersion.Exists(limit => version > limit)) => new DocumentEntry<T>.Newer(stored),
            _ when stored.SchemaVersion.Exists(version => minSchemaVersion.Exists(limit => version < limit)) => new DocumentEntry<T>.Older(stored),
            _ => codec.Decode(stored.Value).Match<DocumentEntry<T>>(
                Succ: value => new DocumentEntry<T>.Decoded(stored.WithValue(value)),
                Fail: error => new DocumentEntry<T>.Corrupt(stored.WithValue(unit), error)),
        };

}
