using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Envelope<T, TRaw> {
    public sealed record Decoded(T Value) : Envelope<T, TRaw>;

    public sealed record Absent : Envelope<T, TRaw>;

    public sealed record Newer(TRaw Raw) : Envelope<T, TRaw>;

    public Option<T> Present => this is Decoded(var value) ? Some(value) : None;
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

    public string Key => this switch {
        Decoded(var stored) => stored.Key,
        Newer(var raw) => raw.Key,
        Older(var raw) => raw.Key,
        Corrupt(var metadata, _) => metadata.Key,
        Missing(var key) => key,
    };

    public Option<Stored<T>> Present => this is Decoded(var stored) ? Some(stored) : None;

    public Fin<Envelope<Stored<T>, Stored<EncodedBytes>>> Envelope()
        => this switch {
            Decoded(var stored) => new Envelope<Stored<T>, Stored<EncodedBytes>>.Decoded(stored),
            Newer(var raw) => new Envelope<Stored<T>, Stored<EncodedBytes>>.Newer(raw),
            Corrupt(_, var error) => error,
            Missing or Older => new Envelope<Stored<T>, Stored<EncodedBytes>>.Absent(),
        };
}

public closed record UpdateOutcome<T> {
    public sealed record Updated(T Value, Revision Revision) : UpdateOutcome<T>;

    public sealed record Incompatible(Stored<EncodedBytes> Raw) : UpdateOutcome<T>;

    public sealed record Conflicted(Stored<T> Remote, MergeOutcome<T>.Conflicted Conflict) : UpdateOutcome<T>;
}

public readonly record struct SchemaRange(Option<int> Minimum = default, Option<int> Maximum = default) {
    internal Fin<Unit> Valid
        => Fault.Unless(Minimum.IfNone(int.MinValue) <= Maximum.IfNone(int.MaxValue), StorageReason.Invalid, this);

    internal int Compare(Option<int> version)
        => (version.IfNone(int.MinValue) > Maximum.IfNone(int.MaxValue), version.IfNone(int.MaxValue) < Minimum.IfNone(int.MinValue)) switch {
            (true, _) => 1,
            (_, true) => -1,
            _ => 0,
        };
}

public sealed record DocumentSet<T>(string Name, StoreCodec<T> Codec, SchemaRange Schema = default, Option<int> WriteVersion = default) {
    private sealed record Proposal(T Value, Precondition Condition, Option<int> Version);

    public Operation<DocumentEntry<T>> Read(string key)
        => Schema.Valid.Reading((target, _) => target.GetDocument(Name, key).Map(plan => plan.Map(found =>
            found.Match(Some: Interpret, None: () => new DocumentEntry<T>.Missing(key)))));

    public Operation<Seq<DocumentEntry<T>>> ListValues(Option<Page> page = default)
        => (page.IfNone(static () => new Page()).Validated(), Schema.Valid)
            .Apply(static (valid, _) => valid)
            .As()
            .Reading((target, stated) => target.ListDocumentValues(Name, stated).Map(plan => plan.Map(rows => rows.Map(Interpret).Strict())));

    public Operation<Revision> Put(string key, T value, Option<Precondition> when = default)
        => Save(key, value, when, WriteVersion);

    private Operation<Revision> Save(string key, T value, Option<Precondition> when, Option<int> version)
        => Precondition.Change(when, () => Codec.Encode(value), (target, content) => target.PutDocument(Name, key, content, version, when), document: true);

    public IO<UpdateOutcome<T>> Update(Store store, string key, Func<Option<T>, Fin<T>> edit, int maxAttempts = 8)
        => Change(store, key, None, current => current.Match(
            Some: stored => edit(Some(stored.Value)).Map(value => Candidate(value, new Precondition.Matching(stored.Revision), stored.SchemaVersion)),
            None: () => edit(None).Map(value => Candidate(value, new Precondition.Absent(), None))), maxAttempts);

    public IO<UpdateOutcome<T>> Update(Store store, Stored<T> ancestor, T local, JsonTypeInfo<T> info, Seq<KeyRule<T>> keyRules = default, int maxAttempts = 8)
        => Change(store, ancestor.Key,
            Schema.Compare(ancestor.SchemaVersion) is 0
                ? Some(new Proposal(local, new Precondition.Matching(ancestor.Revision), WriteVersion || ancestor.SchemaVersion))
                : None,
            current => current.Match(
                Some: latest => Document.Merge(ancestor.Value, local, latest.Value, info, keyRules).Map(merged => merged switch {
                    MergeOutcome<T>.Merged(var value) => Candidate(value, new Precondition.Matching(latest.Revision), latest.SchemaVersion),
                    MergeOutcome<T>.Conflicted conflict => new UpdateOutcome<T>.Conflicted(latest, conflict),
                }),
                None: () => Fault.Of(StorageReason.NotFound, (Name, ancestor.Key))),
            maxAttempts);

    internal DocumentEntry<T> Interpret(Stored<EncodedBytes> stored)
        => Schema.Compare(stored.SchemaVersion) switch {
            > 0 => new DocumentEntry<T>.Newer(stored),
            < 0 => new DocumentEntry<T>.Older(stored),
            _ => Codec.Decode(stored.Value).Match<DocumentEntry<T>>(
                Succ: value => new DocumentEntry<T>.Decoded(stored.WithValue(value)),
                Fail: error => new DocumentEntry<T>.Corrupt(stored.WithValue(unit), error)),
        };

    private IO<UpdateOutcome<T>> Change(Store store, string key, Option<Proposal> first, Func<Option<Stored<T>>, Fin<Either<UpdateOutcome<T>, Proposal>>> edit, int attempts) {
        IO<Either<UpdateOutcome<T>, Proposal>> next = store.Run(Read(key)).Bind(entry => IO.lift(entry switch {
            DocumentEntry<T>.Newer(var raw) => Left<UpdateOutcome<T>, Proposal>(new UpdateOutcome<T>.Incompatible(raw)),
            DocumentEntry<T>.Older(var raw) => Left<UpdateOutcome<T>, Proposal>(new UpdateOutcome<T>.Incompatible(raw)),
            DocumentEntry<T>.Corrupt(_, var error) => error,
            DocumentEntry<T>.Decoded or DocumentEntry<T>.Missing => edit(entry.Present),
        }));

        return IO.lift((Schema.Valid, Fault.Unless(attempts >= 1, StorageReason.Invalid, (Name, key, attempts))).Apply(static (_, _) => unit).As())
            .Bind(_ => Monad.recur(1, attempt => (attempt is 1 ? first.Match(Some: held => IO.pure<Either<UpdateOutcome<T>, Proposal>>(held), None: () => next) : next)
                .Bind(proposal => proposal.Match(
                    Left: outcome => IO.pure(Next.Done<int, UpdateOutcome<T>>(outcome)),
                    Right: held => store.Run(Save(key, held.Value, Some(held.Condition), held.Version))
                        .Map(revision => Next.Done<int, UpdateOutcome<T>>(new UpdateOutcome<T>.Updated(held.Value, revision)))
                        .IfFail(error => attempt < attempts && StorageFailure.CanReplay(error) && StorageReason.All(error, static reason =>
                                reason == StorageReason.Conflict || reason == StorageReason.Taken || reason == StorageReason.NotFound || reason == StorageReason.Contended)
                            ? IO.pure(Next.Loop<int, UpdateOutcome<T>>(attempt + 1))
                            : IO.fail<Next<int, UpdateOutcome<T>>>(error))))).As());
    }

    private Either<UpdateOutcome<T>, Proposal> Candidate(T value, Precondition when, Option<int> version)
        => new Proposal(value, when, WriteVersion || version);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class Document {
    public static Fin<Envelope<T, TRaw>> Decode<T, TRaw>(TRaw raw, Func<TRaw, Fin<T>> decode, Option<int> version, Option<int> maximum, Option<int> minimum = default) {
        SchemaRange range = new(minimum, maximum);
        return range.Valid.Bind(_ => range.Compare(version) switch {
            > 0 => new Envelope<T, TRaw>.Newer(raw),
            < 0 => new Envelope<T, TRaw>.Absent(),
            _ => decode(raw).Map<Envelope<T, TRaw>>(static value => new Envelope<T, TRaw>.Decoded(value)),
        });
    }

    public static Operation<Option<Stored<EncodedBytes>>> Get(string collection, string key)
        => new(Replay.Idempotent, (target, _, _) => target.GetDocument(collection, key));

    public static Operation<Revision> Put(string collection, string key, EncodedBytes content, Option<Precondition> when = default, Option<int> schemaVersion = default)
        => Precondition.Change<EncodedBytes, Revision>(when, () => content, (target, bytes) => target.PutDocument(collection, key, bytes, schemaVersion, when), document: true);

    public static Operation<bool> Delete(string collection, string key, Option<Precondition> when = default)
        => Precondition.Delete(when, target => target.DeleteDocument(collection, key, when), document: true);

    public static Operation<Seq<Stored<Unit>>> List(string collection, Option<Page> page = default)
        => Page.Listed(page, (target, stated) => target.ListDocuments(collection, stated));

    public static Operation<Seq<Stored<EncodedBytes>>> ListValues(string collection, Option<Page> page = default)
        => Page.Listed(page, (target, stated) => target.ListDocumentValues(collection, stated));
}
