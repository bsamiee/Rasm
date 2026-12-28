using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StageEntry(string RelativeName, string StagedKey, string DestinationKey);

public sealed record StagedItem(string RelativeName, string DestinationKey, BlobSource Source, Option<BlobHeaders> Headers = default) {
    public StagedItem(string key, BlobSource source, Option<BlobHeaders> headers = default) : this(key, key, source, headers) { }
}

public sealed record StagePointer(string Key, Option<Precondition> Condition = default, Option<string> GenerationPrefix = default) {
    internal string Destination(Guid stageId, string key)
        => $"{GenerationPrefix.IfNone(() => Key + ".generations").TrimEnd('/')}/{stageId:N}/{key}";
}

[TypeShape(InferClosedTypePolymorphism = true)]
[JsonPolymorphic(TypeDiscriminatorPropertyName = "state")]
[JsonDerivedType(typeof(Prepared), nameof(Prepared))]
[JsonDerivedType(typeof(Sealed), nameof(Sealed))]
[JsonDerivedType(typeof(Committed), nameof(Committed))]
[JsonDerivedType(typeof(Published), nameof(Published))]
public closed record StageState {
    public sealed record Prepared : StageState;

    public sealed record Sealed(Seq<FileReceipt> Receipts) : StageState;

    public sealed record Committed(Seq<FileReceipt> Receipts) : StageState {
        public Option<Precondition> Condition { get; init; }
    }

    public sealed record Published(Seq<FileReceipt> Receipts, Option<Revision> PointerRevision = default) : StageState {
        public Option<Precondition> Condition { get; init; }
    }
}

public sealed record StageManifest(Guid StageId, string StagePrefix, Seq<StageEntry> Entries, StageState State) {
    public static StoreCodec<StageManifest> Codec { get; } = StoreCodec.Json<StageManifest>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));

    public Option<StagePointer> Pointer { get; init; }

    [JsonIgnore]
    public Seq<FileReceipt> Receipts => State switch {
        StageState.Prepared => [],
        StageState.Sealed sealedSet => sealedSet.Receipts,
        StageState.Committed decision => decision.Receipts,
        StageState.Published published => published.Receipts,
    };

    public Operation<StageManifest> Seal(DigestKind digest) => Operation.Write(Replay.Idempotent, target => target.SealStage(StageId, StagePrefix, digest));

    public Operation<StageManifest> Commit(Option<Precondition> when = default) => Operation.Write(Replay.Idempotent, target => target.CommitStage(StageId, StagePrefix, when));

    public Operation<Unit> Discard() => Operation.Write(Replay.Idempotent, target => target.DiscardStage(StageId, StagePrefix));

    public Operation<Option<StageManifest>> Recover(Option<Precondition> condition = default)
        => StagedSet.Recover(StagePrefix, NodaTime.Duration.Zero, condition, Some(StageId)).Map(static manifests => manifests.Head);
}

public abstract class StageBackend {
    protected enum StageGate {
        Acquire,
        Hold,
        Release,
    }

    protected closed record StageRecord {
        public sealed record Active(StageManifest Manifest, Option<IO<(Seq<FileReceipt> Receipts, Option<Revision> PointerRevision)>> Publish = default) : StageRecord;

        public sealed record Discarded : StageRecord;
    }

    protected abstract StringComparer EntryComparer { get; }

    protected abstract Fin<Seq<StageEntry>> Validate(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries);

    protected abstract Fin<Unit> ValidateCondition(Option<Precondition> when);

    protected virtual Fin<Unit> ValidatePointer(StagePointer pointer, Seq<StageEntry> entries)
        => Fault.Unless(!entries.Exists(entry => EntryComparer.Equals(entry.StagedKey, pointer.Key) || EntryComparer.Equals(entry.DestinationKey, pointer.Key)),
            StorageReason.Invalid, pointer.Key);

    protected virtual IO<T> Gate<T>(Guid stageId, string prefix, StageGate mode, IO<T> body) => body;

    protected virtual IO<Option<StageManifest>> Recovering(Guid stageId, string prefix, Option<Instant> cutoff, IO<Option<StageManifest>> body)
        => Gate(stageId, prefix, StageGate.Release, body);

    protected abstract IO<Option<StageRecord>> Read(Guid stageId, string prefix);

    protected abstract IO<StageRecord> Write(StageManifest manifest);

    protected abstract IO<StageRecord> Decide(StageManifest decision);

    protected virtual IO<StageRecord> MarkDiscarded(Guid stageId, string prefix) => IO.pure<StageRecord>(new StageRecord.Discarded());

    protected abstract IO<Seq<FileReceipt>> SealEntries(Guid stageId, string prefix, Seq<StageEntry> entries, DigestKind digest);

    protected abstract IO<Unit> Cleanup(Guid stageId, string prefix);

    protected abstract IO<Seq<Guid>> DiscoverStale(string prefix, Option<Instant> cutoff);

    internal Fin<Execution<StageManifest>> Prepare(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries, Option<StagePointer> pointer)
        => from staged in Entries(stageId, prefix, pointer.Fold(entries, (rows, held) => rows.Map(entry => (entry.RelativeName, held.Destination(stageId, entry.DestinationKey)))))
           from allowed in pointer.Traverse(held => ValidatePointer(held, staged)).As()
           let expected = new StageManifest(stageId, prefix, staged, new StageState.Prepared()) { Pointer = pointer }
           select Execution.Direct(Gate(stageId, prefix, StageGate.Acquire,
               from existing in Read(stageId, prefix)
               from record in existing.Match(Some: IO.pure, None: () => Write(expected))
               from prepared in record is StageRecord.Active { Manifest: var found } && Matches(found, expected)
                   ? IO.pure(found)
                   : IO.fail<StageManifest>(Rejected(stageId, prefix, record))
               select prepared));

    internal Fin<Execution<Option<StageManifest>>> Lookup(Guid stageId, string prefix)
        => Validate(stageId, prefix, []).Map(_ => Execution.Direct(
            Read(stageId, prefix).Map(static record => record.Bind(static held => held is StageRecord.Active active ? Some(active.Manifest) : None))));

    internal Fin<Execution<StageManifest>> Seal(Guid stageId, string prefix, DigestKind digest)
        => Scoped(stageId, prefix, StageGate.Hold,
            from existing in Required(stageId, prefix)
            from record in existing is StageRecord.Active { Manifest: { State: StageState.Prepared } current }
                ? SealEntries(stageId, prefix, current.Entries, digest).Bind(receipts => Write(current with { State = new StageState.Sealed(receipts) }))
                : IO.pure(existing)
            from result in record is StageRecord.Active active && active.Manifest.State is not StageState.Prepared
                && Aligned(active.Manifest, active.Manifest.Receipts) && active.Manifest.Receipts.ForAll(receipt => receipt.Digest.Kind == digest)
                ? IO.pure(active.Manifest)
                : IO.fail<StageManifest>(Rejected(stageId, prefix, record))
            select result);

    internal Fin<Execution<StageManifest>> Commit(Guid stageId, string prefix, Option<Precondition> when)
        => ValidateCondition(when).Bind(_ => Scoped(stageId, prefix, StageGate.Release,
            Required(stageId, prefix).Bind(record => Finish(stageId, prefix, record, when, sweep: false)), static manifest => manifest));

    internal Fin<Execution<Unit>> Discard(Guid stageId, string prefix)
        => Scoped(stageId, prefix, StageGate.Release,
            Read(stageId, prefix).Bind(found => found.Traverse(record => Discarded(stageId, prefix, record)).As()).Map(static _ => unit));

    private IO<Unit> Discarded(Guid stageId, string prefix, StageRecord record)
        => record switch {
            StageRecord.Discarded => Cleanup(stageId, prefix),
            StageRecord.Active { Manifest.State: StageState.Committed or StageState.Published } => IO.fail<Unit>(Rejected(stageId, prefix, record)),
            StageRecord.Active => MarkDiscarded(stageId, prefix).Bind(decision => decision is StageRecord.Discarded
                ? Cleanup(stageId, prefix)
                : IO.fail<Unit>(Rejected(stageId, prefix, decision))),
        };

    internal Fin<Execution<Seq<StageManifest>>> Recover(string prefix, NodaTime.Duration staleAfter, Option<Precondition> when, IO<Instant> now, Option<Guid> stage) {
        return (Fault.Unless(staleAfter >= NodaTime.Duration.Zero, StorageReason.Invalid, (Prefix: prefix, StaleAfter: staleAfter)),
                Validate(Guid.Empty, prefix, []),
                ValidateCondition(when))
            .Apply((_, _, _) => Execution.Direct(staleAfter == NodaTime.Duration.Zero
                ? Sweep(None)
                : now.Bind(at => staleAfter > at - Instant.MinValue ? IO.pure(Seq<StageManifest>()) : Sweep(Some(at - staleAfter)))))
            .As();

        IO<Seq<StageManifest>> Sweep(Option<Instant> cutoff)
            => stage.Map(static id => IO.pure(Seq(id))).IfNone(() => DiscoverStale(prefix, cutoff))
                .Bind(found => found.Map<K<IO, Option<StageManifest>>>(id => Recovered(id, prefix, cutoff, when, stage.IsNone)).PartitionFallible().As())
                .Bind(static outcome => {
                    Seq<StageManifest> recovered = outcome.Succs.Somes();
                    return outcome.Fails.IsEmpty ? IO.pure(recovered) : IO.fail<Seq<StageManifest>>(
                        StorageFailure.Interrupted(recovered.Map<object>(static manifest => manifest), Error.Many(outcome.Fails)));
                });
    }

    private IO<Option<StageManifest>> Recovered(Guid id, string prefix, Option<Instant> cutoff, Option<Precondition> when, bool sweep)
        => Recovering(id, prefix, cutoff,
            Read(id, prefix).Bind(found => found.Match(
                Some: record => record switch {
                    StageRecord.Active { Manifest.State: StageState.Prepared } or StageRecord.Discarded
                        => Discarded(id, prefix, record).Map(static _ => Option<StageManifest>.None),
                    StageRecord.Active { Manifest.State: StageState.Published } when sweep
                        => Cleanup(id, prefix).Map(static _ => Option<StageManifest>.None),
                    StageRecord.Active => Finish(id, prefix, record, when, sweep: true).Map(Some),
                },
                None: () => Cleanup(id, prefix).Map(static _ => Option<StageManifest>.None))));

    private IO<StageManifest> Finish(Guid id, string prefix, StageRecord record, Option<Precondition> when, bool sweep)
        => record switch {
            StageRecord.Active { Manifest: { State: StageState.Sealed { Receipts: var receipts } } sealedSet }
                => from aligned in IO.lift(Fault.Unless(Aligned(sealedSet, receipts), StorageReason.Corrupt, sealedSet))
                   let condition = sealedSet.Pointer.IsSome ? Some<Precondition>(new Precondition.Absent()) : when
                   let decision = sealedSet with { State = new StageState.Committed(receipts) { Condition = condition } }
                   from accepted in Decide(decision)
                   from published in accepted is StageRecord.Active { Manifest: var held } && Matches(held, decision)
                       ? Complete(id, prefix, accepted, condition, sweep: false)
                       : IO.fail<StageManifest>(Rejected(id, prefix, accepted))
                   select published,
            _ => Complete(id, prefix, record, when, sweep),
        };

    private IO<StageManifest> Complete(Guid id, string prefix, StageRecord record, Option<Precondition> when, bool sweep)
        => record switch {
            StageRecord.Active { Manifest: { State: StageState.Published published } terminal } when sweep || when.IsNone || published.Condition == when
                => Cleaned(terminal),
            StageRecord.Active { Manifest: { State: StageState.Committed decision } committed, Publish: var work }
                when (sweep || when.IsNone || decision.Condition == when) && Aligned(committed, decision.Receipts)
                => from publish in IO.lift(work.ToFin(Fault.Of(StorageReason.Corrupt, committed)))
                   from accepted in publish
                   from valid in IO.lift(Fault.Unless(Aligned(committed, accepted.Receipts) && committed.Pointer.IsSome == accepted.PointerRevision.IsSome,
                       StorageReason.Corrupt, committed))
                   let terminal = committed with { State = new StageState.Published(accepted.Receipts, accepted.PointerRevision) { Condition = decision.Condition } }
                   from written in FilePublication.AfterClaim(Write(terminal), terminal)
                   from completed in written is StageRecord.Active { Manifest: var held } && Matches(held, terminal)
                       ? Cleaned(held)
                       : IO.fail<StageManifest>(new StorageFailure(WriteDisposition.Committed, terminal, Rejected(id, prefix, written)))
                   select completed,
            _ => IO.fail<StageManifest>(Rejected(id, prefix, record)),
        };

    private IO<StageManifest> Cleaned(StageManifest terminal)
        => FilePublication.AfterClaim(Cleanup(terminal.StageId, terminal.StagePrefix), terminal).Map(_ => terminal);

    private IO<StageRecord> Required(Guid id, string prefix)
        => Read(id, prefix).Bind(found => IO.lift(found.Filter(static record => record is StageRecord.Active)
            .ToFin(Fault.Of(StorageReason.NotFound, (Stage: id, Prefix: prefix)))));

    private Fin<Execution<T>> Scoped<T>(Guid id, string prefix, StageGate mode, IO<T> body, Func<T, object>? receipt = null)
        => Validate(id, prefix, []).Map(_ => Execution.Direct(Gate(id, prefix, mode, body), receipt));

    protected Fin<Seq<StageEntry>> Entries(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => from nonEmpty in Fault.Unless(!entries.IsEmpty, StorageReason.Invalid, (Stage: stageId, Prefix: prefix))
           from unique in toSeq(entries.CountBy(static entry => entry.RelativeName, EntryComparer).Concat(entries.CountBy(static entry => entry.DestinationKey, EntryComparer)))
               .Traverse(static count => Fault.Unless(count.Value is 1, StorageReason.Invalid, (Entry: count.Key, Uses: count.Value))).As()
           from staged in Validate(stageId, prefix, entries)
           select staged;

    private static bool Matches(StageManifest actual, StageManifest expected)
        => actual.StageId == expected.StageId && string.Equals(actual.StagePrefix, expected.StagePrefix, StringComparison.Ordinal)
            && actual.Pointer == expected.Pointer && actual.Entries.AsEnumerable().SequenceEqual(expected.Entries)
            && actual.Receipts.AsEnumerable().SequenceEqual(expected.Receipts)
            && ((actual.State, expected.State) switch {
                (StageState.Prepared, StageState.Prepared) or (StageState.Sealed, StageState.Sealed) => true,
                (StageState.Committed left, StageState.Committed right) => left.Condition == right.Condition,
                (StageState.Published left, StageState.Published right) => left.Condition == right.Condition && left.PointerRevision == right.PointerRevision,
                _ => false,
            });

    private static bool Aligned(StageManifest manifest, Seq<FileReceipt> receipts)
        => !receipts.IsEmpty && receipts.Count == manifest.Entries.Count && manifest.Entries.Zip(receipts)
            .ForAll(static pair => pair.Second.ByteCount >= 0 && string.Equals(pair.First.DestinationKey, pair.Second.Key, StringComparison.Ordinal));

    private static Fault<StorageReason> Rejected(Guid stageId, string prefix, StageRecord record)
        => Fault.Of(StorageReason.PreconditionFailed, (Stage: stageId, Prefix: prefix, Record: record));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StagedSet {
    public static Operation<StageManifest> Prepare(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries, Option<StagePointer> pointer = default)
        => Operation.Write(Replay.Idempotent, target => target.PrepareStage(stageId, prefix, entries, pointer));

    public static Operation<Option<StageManifest>> Lookup(Guid stageId, string prefix)
        => new(Replay.Idempotent, (target, _, _) => target.LookupStage(stageId, prefix));

    public static Operation<Seq<StageManifest>> Recover(string prefix, NodaTime.Duration staleAfter, Option<Precondition> when = default, Option<Guid> stage = default)
        => Operation.Write(Replay.Idempotent, target => target.RecoverStages(prefix, staleAfter, when, stage));

    public static IO<StageManifest> PublishFiles(Store store, FolderPath folder, Guid stageId, string prefix,
        Seq<(FilePath Path, Func<FilePath, IO<Unit>> Write)> files, Func<StageManifest, IO<Unit>>? checkpoint = null, Option<Precondition> condition = default)
        => IO.lift(files.Traverse(file => folder.RelativeKey(file.Path).Map(key => new StagedItem(key, new BlobSource.PathWriter(file.Write, file.Path.Extension)))).As())
            .Bind(items => Publish(store, stageId, prefix, items, DigestKind.Xxh128, Optional(checkpoint), condition));

    public static IO<StageManifest> Publish(Store store, Guid stageId, string prefix, Seq<StagedItem> items, DigestKind digest,
        Option<Func<StageManifest, IO<Unit>>> checkpoint = default, Option<Precondition> condition = default, Option<StagePointer> pointer = default)
        => from sealedSet in store.Run(Prepare(stageId, prefix, items.Map(static item => (item.RelativeName, item.DestinationKey)), pointer))
               .Using(
                   prepared =>
                       from checkpointed in checkpoint.Fold(unitIO, (_, save) => save(prepared))
                       from written in items.Zip(prepared.Entries).IterM(row => store.Run(StageWrite(row.Second, row.First.Source, row.First.Headers)))
                       from sealedSet in store.Run(prepared.Seal(digest))
                       select sealedSet,
                   (prepared, result) => result.IsFail ? store.Run(prepared.Discard()) : unitIO)
           from decided in checkpoint.Fold(unitIO, (_, save) => save(sealedSet))
           from published in store.Run(sealedSet.Commit(condition))
           select published;

    public static IO<(StageManifest Manifest, string Key, Revision Revision)> PublishManifest(Store store, Guid stageId, string prefix, string manifestKey,
        Seq<StagedItem> items, DigestKind digest, Option<Func<StageManifest, IO<Unit>>> checkpoint = default, Option<Precondition> manifestCondition = default)
        => from manifest in Publish(store, stageId, prefix, items, digest, checkpoint, pointer: new StagePointer(manifestKey, manifestCondition))
           from revision in IO.lift(Fin<Revision> () => manifest.State is StageState.Published published
               ? published.PointerRevision.ToFin(Fault.Of(StorageReason.Unreadable, manifestKey))
               : Fault.Of(StorageReason.Unreadable, manifestKey))
           select (Manifest: manifest, Key: manifestKey, Revision: revision);

    public static Operation<Option<StageManifest>> ReadManifest(string manifestKey)
        => Blob.Read(manifestKey, static (meta, content) => StageManifest.Codec.Read(content)
            .Bind(manifest => IO.lift(Fin<StageManifest> () => manifest.State switch {
                StageState.Published published => manifest with { State = published with { PointerRevision = Some(meta.Revision) } },
                StageState.Committed legacy => manifest with { State = new StageState.Published(legacy.Receipts, meta.Revision) { Condition = legacy.Condition } },
                StageState.Prepared or StageState.Sealed => Fault.Of(StorageReason.Corrupt, meta.Key),
            })));

    public static IO<Seq<FileReceipt>> PublishDirectory(FolderPath target, Seq<StagedItem> items, Option<DigestKind> digest = default,
        Durability durability = Durability.ContentAndDirectory) {
        DigestKind kind = digest.IfNone(DigestKind.Xxh128);
        Durability content = durability is Durability.Atomic ? Durability.Atomic : Durability.Content;
        return from parsed in IO.lift(
                   from nonEmpty in Fault.Unless(!items.IsEmpty, StorageReason.Invalid, target)
                   from segments in items.Traverse(item => FolderAddress.Parts(item.RelativeName).Map(parts => (Parts: parts, Item: item))).As()
                   let allNames = items.Map(static item => item.RelativeName).ToFrozenSet(StringComparer.OrdinalIgnoreCase)
                   from unique in Fault.Unless(allNames.Count == items.Count, StorageReason.Invalid, target)
                   from noAncestors in items.Traverse(item => Fault.Unless(!FolderAddress.HasPrefixParent(item.RelativeName, allNames), StorageReason.Invalid, item.RelativeName)).As()
                   select segments)
               from parent in IO.lift(FolderPath.From(Path.GetDirectoryName(target.To()) ?? target.To()))
               from created in NativeFiles.OffUi(NativeFiles.Answered(parent, IO.lift(() => Directory.CreateDirectory(parent))))
               from receipts in FileStage.Reserved(parent).Using(
                   scratch =>
                       from staged in parsed.MapM(row => WriteDirectoryItem(scratch, row.Parts, row.Item, kind, content))
                       from distinct in FilePublication.DistinctDestinations(staged.Map(static row => row.Path))
                       from synced in durability.Flush(staged.Bind(row => IntermediateFolders(row.Path.Folder, scratch)))
                       from published in FilePublication.PublishDirectory(scratch, target, durability)
                       select staged.Map(static row => row.Receipt),
                   FileStage.Removed)
               select receipts;
    }

    private static Operation<Unit> StageWrite(StageEntry entry, BlobSource source, Option<BlobHeaders> headers) {
        BlobHeaders content = headers.IfNone(static () => new BlobHeaders());
        return new Operation<Unit>(Replay.Once, (target, scope, _) => Scope.Writable(scope).Bind(_ => source.SingleFile).Bind(_ =>
            target.Staging is FolderStaging folder
                ? Execution.Direct(folder.Write(entry, source, content))
                : Blob.PlanWrite(target, scope, new BlobTarget.Named(entry.StagedKey), source, content, None)
                    .Map(static write => write.Map(static _ => unit))));
    }

    private static Seq<FolderPath> IntermediateFolders(FolderPath folder, FolderPath root)
        => folder == root || Path.GetDirectoryName(folder.To()) is not { Length: > 0 } parent
            ? []
            : folder.Cons(IntermediateFolders(FolderPath.Of(parent), root));

    private static IO<(FilePath Path, FileReceipt Receipt)> WriteDirectoryItem(FolderPath scratchDir, Seq<NamePart> parts, StagedItem item, DigestKind digest, Durability durability)
        => from path in IO.lift(scratchDir.File(parts))
           from written in item.Source.WriteTo(path, FileWriteMode.CreateNew, durability)
           from receipt in (
               from stream in use(path.OpenRead)
               from fileId in FilePublication.Identity(stream.SafeFileHandle, path)
               from hashed in FolderEntries.HashedStream(stream, digest)
               select new FileReceipt(item.DestinationKey, hashed.ByteCount, hashed.Digest, fileId) { Headers = item.Headers }).Bracket()
           select (Path: path, Receipt: receipt);
}
