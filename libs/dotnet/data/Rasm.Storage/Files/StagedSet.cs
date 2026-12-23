using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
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
               from created in FilePublication.OffUi(FilePublication.Answered(parent, IO.lift(() => Directory.CreateDirectory(parent))))
               from receipts in FilePublication.ReserveScratchDir(parent).Using(
                   scratch =>
                       from staged in parsed.MapM(row => WriteDirectoryItem(scratch, row.Parts, row.Item, kind, content))
                       from distinct in FilePublication.DistinctDestinations(staged.Map(static row => row.Path))
                       from synced in FilePublication.Flushed(staged.Bind(row => IntermediateFolders(row.Path.Folder, scratch)), durability)
                       from published in FilePublication.PublishDirectory(scratch, target, durability)
                       select staged.Map(static row => row.Receipt),
                   FilePublication.RemoveScratchDir)
               select receipts;
    }

    private static Operation<Unit> StageWrite(StageEntry entry, BlobSource source, Option<BlobHeaders> headers) {
        BlobHeaders content = headers.IfNone(static () => new BlobHeaders());
        return new Operation<Unit>(Replay.Once, (target, scope, _) => Scope.Writable(scope).Bind(_ =>
            target is FolderInterpreter folder
                ? Execution.Direct(folder.WriteStaged(entry, source, content))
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
               from hashed in FolderInterpreter.HashedStream(stream, digest)
               select new FileReceipt(item.DestinationKey, hashed.ByteCount, hashed.Digest, fileId) { Headers = item.Headers }).Bracket()
           select (Path: path, Receipt: receipt);
}
