using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Data.Files;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StageEntry(string RelativeName, string StagedKey, string DestinationKey);

[TypeShape(InferClosedTypePolymorphism = true)]
[JsonPolymorphic(TypeDiscriminatorPropertyName = "state")]
[JsonDerivedType(typeof(Prepared), nameof(Prepared))]
[JsonDerivedType(typeof(Sealed), nameof(Sealed))]
[JsonDerivedType(typeof(Committed), nameof(Committed))]
public closed record StageState {
    public sealed record Prepared : StageState;

    public sealed record Sealed(Seq<FileReceipt> Receipts) : StageState;

    public sealed record Committed(Seq<FileReceipt> Receipts) : StageState {
        public Option<Precondition> Condition { get; init; }
    }
}

public sealed record StageManifest(Guid StageId, string StagePrefix, Seq<StageEntry> Entries, StageState State) {
    public static StoreCodec<StageManifest> Codec { get; } = StoreCodec.Json<StageManifest>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));

    [JsonIgnore]
    public Seq<FileReceipt> Receipts => State switch {
        StageState.Prepared => [],
        StageState.Sealed { Receipts: var receipts } => receipts,
        StageState.Committed { Receipts: var receipts } => receipts,
    };

    public Operation<StageManifest> Seal(DigestKind digest) => Operation.Write(Replay.Idempotent, target => target.SealStage(StageId, StagePrefix, digest));

    public Operation<StageManifest> Commit(Option<Precondition> when = default) => Operation.Write(Replay.Idempotent, target => target.CommitStage(StageId, StagePrefix, when));

    public Operation<Unit> Discard() => Operation.Write(Replay.Idempotent, target => target.DiscardStage(StageId, StagePrefix));

    public Operation<Option<StageManifest>> Recover(Option<Precondition> condition = default)
        => StagedSet.Recover(StagePrefix, NodaTime.Duration.Zero, condition, Some(StageId)).Map(static manifests => manifests.Head);
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class StageBackend {
    protected enum StageGate {
        Acquire,
        Hold,
        Release,
    }

    protected closed record StageRecord {
        public sealed record Active(StageManifest Manifest) : StageRecord;

        public sealed record Discarded : StageRecord;
    }

    protected abstract StringComparer EntryComparer { get; }

    protected abstract Fin<Seq<StageEntry>> Validate(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries);

    protected abstract Fin<Unit> ValidateCondition(Option<Precondition> when);

    protected virtual IO<T> Gate<T>(Guid stageId, string prefix, StageGate mode, IO<T> body) => body;

    protected virtual IO<Option<StageManifest>> Recovering(Guid stageId, string prefix, Option<Instant> cutoff, IO<Option<StageManifest>> body) => Gate(stageId, prefix, StageGate.Release, body);

    protected abstract IO<Option<StageRecord>> Read(Guid stageId, string prefix);

    protected abstract IO<StageRecord> Write(StageManifest manifest);

    protected virtual IO<StageRecord> MarkDiscarded(Guid stageId, string prefix) => IO.pure<StageRecord>(new StageRecord.Discarded());

    protected abstract IO<Seq<FileReceipt>> SealEntries(Guid stageId, string prefix, Seq<StageEntry> entries, DigestKind digest);

    protected abstract IO<Seq<(StageEntry Entry, FileReceipt Receipt)>> VerifyEntries(StageManifest manifest, Seq<FileReceipt> receipts, Option<Precondition> when);

    protected abstract IO<Seq<FileReceipt>> PublishEntries(StageManifest manifest, Seq<(StageEntry Entry, FileReceipt Receipt)> pending, Option<Precondition> when);

    protected abstract IO<Unit> Cleanup(Guid stageId, string prefix);

    protected abstract IO<Seq<Guid>> DiscoverStale(string prefix, Option<Instant> cutoff);

    // --- [TRANSITIONS]

    internal Fin<IO<IO<StageManifest>>> Prepare(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => Entries(stageId, prefix, entries).Map(staged => Gate(
                stageId,
                prefix,
                StageGate.Acquire,
                from existing in Read(stageId, prefix)
                from record in existing.Match(
                    Some: static held => IO.pure(held),
                    None: () => Write(new StageManifest(stageId, prefix, staged, new StageState.Prepared())))
                from prepared in record switch {
                    StageRecord.Active { Manifest: { State: StageState.Prepared } held } when held.StageId == stageId
                        && string.Equals(held.StagePrefix, prefix, StringComparison.Ordinal) && held.Entries == staged => IO.pure(held),
                    StageRecord.Active or StageRecord.Discarded => IO.fail<StageManifest>(Rejected(stageId, prefix, record)),
                }
                select prepared)
            .Map(IO.pure));

    internal Fin<IO<IO<StageManifest>>> Seal(Guid stageId, string prefix, DigestKind digest)
        => Validate(stageId, prefix, []).Map(_ => Gate(
                stageId,
                prefix,
                StageGate.Hold,
                from existing in Required(stageId, prefix)
                from record in existing switch {
                    StageRecord.Active { Manifest: { State: StageState.Prepared } current } => SealEntries(stageId, prefix, current.Entries, digest)
                        .Bind(receipts => Write(current with { State = new StageState.Sealed(receipts) })),
                    StageRecord.Active or StageRecord.Discarded => IO.pure(existing),
                }
                from result in record switch {
                    StageRecord.Active { Manifest: { State: StageState.Sealed { Receipts: var held } } sealedSet }
                        when Aligned(sealedSet, held) && held.ForAll(receipt => receipt.Digest.Kind == digest) => IO.pure(sealedSet),
                    StageRecord.Active or StageRecord.Discarded => IO.fail<StageManifest>(Rejected(stageId, prefix, record)),
                }
                select result)
            .Map(IO.pure));

    internal Fin<IO<IO<StageManifest>>> Commit(Guid stageId, string prefix, Option<Precondition> when)
        => (Validate(stageId, prefix, []), ValidateCondition(when))
            .Apply((_, _) => Gate(stageId, prefix, StageGate.Release, Required(stageId, prefix).Bind(record => Finish(stageId, prefix, record, when))).Map(IO.pure))
            .As();

    internal Fin<IO<IO<Unit>>> Discard(Guid stageId, string prefix)
        => Validate(stageId, prefix, []).Map(_ => Gate(stageId, prefix, StageGate.Release,
                from existing in Read(stageId, prefix)
                from decision in existing.Traverse(record => Discard(stageId, prefix, record)).As()
                select unit)
            .Map(IO.pure));

    private IO<Unit> Discard(Guid stageId, string prefix, StageRecord record)
        => record switch {
            StageRecord.Discarded => Cleanup(stageId, prefix),
            StageRecord.Active { Manifest.State: StageState.Committed } => IO.fail<Unit>(Rejected(stageId, prefix, record)),
            StageRecord.Active => MarkDiscarded(stageId, prefix).Bind(decision => decision is StageRecord.Discarded
                ? Cleanup(stageId, prefix)
                : IO.fail<Unit>(Rejected(stageId, prefix, decision))),
        };

    internal Fin<IO<IO<Seq<StageManifest>>>> Recover(string prefix, NodaTime.Duration staleAfter, Option<Precondition> when, IO<Instant> now, Option<Guid> stage) {
        return (Fault.Unless(staleAfter >= NodaTime.Duration.Zero, DataReason.Invalid, (Prefix: prefix, StaleAfter: staleAfter)),
                Validate(Guid.Empty, prefix, []),
                ValidateCondition(when))
            .Apply((_, _, _) => (staleAfter == NodaTime.Duration.Zero
                ? Recover(None)
                : now.Bind(at => staleAfter > at - Instant.MinValue ? IO.pure(Seq<StageManifest>()) : Recover(Some(at - staleAfter))))
                .Map(IO.pure))
            .As();

        IO<Seq<StageManifest>> Recover(Option<Instant> cutoff)
            => stage.Map(static id => IO.pure(Seq(id))).IfNone(() => DiscoverStale(prefix, cutoff))
                .Bind(found => found.Map<K<IO, Option<StageManifest>>>(stageId => Recovered(stageId, prefix, cutoff, when)).PartitionFallible().As())
                .Bind(static outcome => outcome.Fails.IsEmpty ? IO.pure(outcome.Succs.Somes()) : IO.fail<Seq<StageManifest>>(Error.Many(outcome.Fails)));
    }

    private IO<Option<StageManifest>> Recovered(Guid stageId, string prefix, Option<Instant> cutoff, Option<Precondition> when)
        => Recovering(stageId, prefix, cutoff,
            from existing in Read(stageId, prefix)
            from decision in existing.Match(
                Some: record => record is StageRecord.Active { Manifest.State: StageState.Prepared } ? MarkDiscarded(stageId, prefix) : IO.pure(record),
                None: static () => IO.pure<StageRecord>(new StageRecord.Discarded()))
            from result in decision switch {
                StageRecord.Discarded => Cleanup(stageId, prefix).Map(static _ => Option<StageManifest>.None),
                StageRecord.Active => Finish(stageId, prefix, decision, when).Map(Some),
            }
            select result);

    private IO<StageManifest> Finish(Guid stageId, string prefix, StageRecord record, Option<Precondition> when)
        => record switch {
            StageRecord.Active { Manifest: { State: StageState.Sealed { Receipts: var receipts } } manifest } => Publish(manifest, receipts, when),
            StageRecord.Active { Manifest: { State: StageState.Committed committed } manifest }
                when committed.Condition.IsNone || when.IsNone || committed.Condition == when => Publish(manifest, committed.Receipts, committed.Condition || when),
            StageRecord.Active or StageRecord.Discarded => IO.fail<StageManifest>(Rejected(stageId, prefix, record)),
        };

    private IO<StageManifest> Publish(StageManifest manifest, Seq<FileReceipt> receipts, Option<Precondition> when)
        => from aligned in IO.lift(Fault.Unless(Aligned(manifest, receipts), DataReason.Corrupt, manifest))
           from pending in VerifyEntries(manifest, receipts, when)
           let committed = manifest with { State = new StageState.Committed(receipts) { Condition = when } }
           from decision in manifest.State is StageState.Sealed ? Write(committed) : IO.pure<StageRecord>(new StageRecord.Active(committed))
           from accepted in IO.lift(Fault.Unless(decision is StageRecord.Active { Manifest: var held } && held == committed, DataReason.PreconditionFailed, decision))
           from published in PublishEntries(committed, pending, when)
           from complete in IO.lift(Fault.Unless(Aligned(committed, published), DataReason.Corrupt, committed))
           from cleaned in Cleanup(committed.StageId, committed.StagePrefix)
           select committed with { State = new StageState.Committed(published) { Condition = when } };

    // --- [MANIFESTS]

    private IO<StageRecord> Required(Guid stageId, string prefix) => Read(stageId, prefix).Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, (Stage: stageId, Prefix: prefix)))));

    protected Fin<Seq<StageEntry>> Entries(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => (Fault.Unless(!entries.IsEmpty, DataReason.Invalid, (Stage: stageId, Prefix: prefix)),
                toSeq(entries.CountBy(static entry => entry.RelativeName, EntryComparer).Concat(entries.CountBy(static entry => entry.DestinationKey, EntryComparer)))
                    .Traverse(static count => Fault.Unless(count.Value is 1, DataReason.Invalid, (Entry: count.Key, Uses: count.Value)))
                    .As())
            .Apply(static (_, _) => unit)
            .As()
            .Bind(_ => Validate(stageId, prefix, entries));

    private static bool Aligned(StageManifest manifest, Seq<FileReceipt> receipts)
        => !receipts.IsEmpty && receipts.Count == manifest.Entries.Count && manifest.Entries.Zip(receipts)
            .ForAll(static pair => pair.Second.ByteCount >= 0 && string.Equals(pair.First.DestinationKey, pair.Second.Key, StringComparison.Ordinal));

    private static Fault<DataReason> Rejected(Guid stageId, string prefix, StageRecord record) => Fault.Of(DataReason.PreconditionFailed, (Stage: stageId, Prefix: prefix, Record: record));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StagedSet {
    public static Operation<StageManifest> Prepare(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => Operation.Write(Replay.Idempotent, target => target.PrepareStage(stageId, prefix, entries));

    public static Operation<Seq<StageManifest>> Recover(string prefix, NodaTime.Duration staleAfter, Option<Precondition> when = default, Option<Guid> stage = default)
        => Operation.Write(Replay.Idempotent, target => target.RecoverStages(prefix, staleAfter, when, stage));

    public static IO<StageManifest> PublishFiles(Store store, FolderPath folder, Guid stageId, string prefix,
        Seq<(FilePath Path, Func<FilePath, IO<Unit>> Write)> files, Func<StageManifest, IO<Unit>> checkpoint, Option<Precondition> condition = default)
        => from prepared in store.Run(Prepare(stageId, prefix, files.Map(file =>
               (Path.GetFileName(file.Path.To()), Path.GetRelativePath(folder.To(), file.Path.To())))))
           from written in (checkpoint(prepared) >> files.Zip(prepared.Entries).MapM(row =>
               IO.lift(FilePath.From(Path.Combine(folder.To(), row.Second.StagedKey))).Bind(row.First.Write)).Map(unit))
               | @catch(error => store.Run(prepared.Discard()).Uninterrupted
                   .MapFail(cleanup => error + cleanup) >> IO.fail<Unit>(error))
           from sealedSet in store.Run(prepared.Seal(DigestKind.Xxh128))
           from decided in checkpoint(sealedSet)
           from committed in store.Run(sealedSet.Commit(condition))
           select committed;
}
