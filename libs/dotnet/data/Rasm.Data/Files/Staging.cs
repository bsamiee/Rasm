using System.Net.Mime;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Data.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum StageVisibility {
    PerEntry,
    AtomicDirectory,
    CommittedManifest,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StageEntry(string RelativeName, string StagedKey, string DestinationKey);

public closed record StagedSource {
    public sealed record Bytes(ReadOnlyMemory<byte> Data, Option<BlobHeaders> Headers = default) : StagedSource;

    public sealed record Input(Func<IO<Stream>> Open, Option<BlobHeaders> Headers = default) : StagedSource;

    public sealed record Writer(Func<Stream, IO<Unit>> Encode, Option<BlobHeaders> Headers = default) : StagedSource;

    public sealed record File(FilePath Path, Option<BlobHeaders> Headers = default) : StagedSource;

    public sealed record PathWriter(Func<FilePath, IO<Unit>> Write, Option<FileExtension> Suffix = default) : StagedSource;
}

public sealed record StagedItem(string RelativeName, string DestinationKey, StagedSource Source);

public sealed record PublishedSet(Guid StageId, string ManifestKey, Revision ManifestRevision, StageVisibility Visibility, Seq<FileReceipt> Receipts);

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
        => from entries in IO.lift(files.Traverse(file => RelativeEntry(folder, file.Path)).As())
           from distinct in FilePublication.DistinctDestinations(files.Map(static file => file.Path))
           from prepared in store.Run(Prepare(stageId, prefix, entries))
           from written in (checkpoint(prepared) >> files.Zip(prepared.Entries).MapM(row =>
               from staged in IO.lift(FilePath.From(Path.Join(folder.To(), row.Second.StagedKey)))
               from created in FilePublication.OffUi(FilePublication.Answered(staged.Folder, IO.lift(() => Directory.CreateDirectory(staged.Folder))))
               from produced in row.First.Write(staged)
               select unit).Map(unit))
               | @catch(error => store.Run(prepared.Discard()).Uninterrupted
                   .MapFail(cleanup => error + cleanup) >> IO.fail<Unit>(error))
           from sealedSet in store.Run(prepared.Seal(DigestKind.Xxh128))
           from decided in checkpoint(sealedSet)
           from committed in store.Run(sealedSet.Commit(condition))
           select committed;

    public static IO<StageManifest> Publish(Store store, Guid stageId, string prefix, Seq<StagedItem> items, DigestKind digest,
        Option<Func<StageManifest, IO<Unit>>> checkpoint = default, Option<Precondition> condition = default)
        => from prepared in store.Run(Prepare(stageId, prefix, items.Map(static item => (item.RelativeName, item.DestinationKey))))
           from written in (checkpoint.Traverse(step => step(prepared)).As() >> items.Zip(prepared.Entries).MapM(row =>
               store.Run(StageWrite(row.Second, row.First.Source))).Map(unit))
               | @catch(error => store.Run(prepared.Discard()).Uninterrupted
                   .MapFail(cleanup => error + cleanup) >> IO.fail<Unit>(error))
           from sealedSet in store.Run(prepared.Seal(digest))
           from decided in checkpoint.Traverse(step => step(sealedSet)).As()
           from committed in store.Run(sealedSet.Commit(condition))
           select committed;

    public static IO<Seq<FileReceipt>> PublishDirectory(FolderPath target, Seq<StagedItem> items, Option<DigestKind> digest = default,
        Durability durability = Durability.ContentAndDirectory) {
        DigestKind kind = digest.IfNone(DigestKind.Xxh128);
        Durability contentDurability = durability is Durability.Atomic ? Durability.Atomic : Durability.Content;
        return from valid in IO.lift(
                   from nonEmpty in Fault.Unless(!items.IsEmpty, DataReason.Invalid, target)
                   from parsed in items.Traverse(item => FolderAddress.Parts(item.RelativeName).Map(parts => (Parts: parts, Item: item))).As()
                   let allNames = items.Map(static item => item.RelativeName).ToFrozenSet(StringComparer.OrdinalIgnoreCase)
                   from unique in Fault.Unless(allNames.Count == items.Count, DataReason.Invalid, target)
                   from noAncestors in items.Traverse(item => Fault.Unless(!FolderAddress.HasPrefixParent(item.RelativeName, allNames), DataReason.Invalid, item.RelativeName)).As()
                   select parsed)
               from parent in IO.lift(FolderPath.From(Path.GetDirectoryName(target.To()) ?? target.To()))
               from created in FilePublication.OffUi(FilePublication.Answered(parent, IO.lift(() => Directory.CreateDirectory(parent))))
               from receipts in FilePublication.ReserveScratchDir(parent).Using(
                   scratchDir =>
                       from staged in valid.MapM(row => WriteDirectoryItem(scratchDir, row.Parts, row.Item, kind, contentDurability))
                       from distinct in FilePublication.DistinctDestinations(staged.Map(static row => row.Path))
                       from syncedDirs in FilePublication.Flushed(staged.Bind(row => IntermediateFolders(row.Path.Folder, scratchDir)), durability)
                       from published in FilePublication.PublishDirectory(scratchDir, target, durability)
                       select staged.Map(static row => row.Receipt),
                   static scratchDir => FilePublication.RemoveScratchDir(scratchDir).Uninterrupted)
               select receipts;
    }

    public static IO<PublishedSet> PublishManifest(Store store, Guid stageId, string prefix, string manifestKey, Seq<StagedItem> items, DigestKind digest,
        Option<Func<StageManifest, IO<Unit>>> checkpoint = default, Option<Precondition> entryCondition = default, Option<Precondition> manifestCondition = default)
        => from committed in Publish(store, stageId, prefix, items, digest, checkpoint, entryCondition)
           from encoded in IO.lift(StageManifest.Codec.Encode(committed))
           from outcome in store.Run(Blob.Write(
               new BlobTarget.Named(manifestKey),
               new BlobSource.Bytes(encoded.Bytes),
               new BlobHeaders(ContentType: MediaTypeNames.Application.Json),
               manifestCondition))
           from revision in IO.lift(outcome.Value.Revision.ToFin(Fault.Of(DataReason.Unreadable, manifestKey)))
           select new PublishedSet(committed.StageId, manifestKey, revision, StageVisibility.CommittedManifest, committed.Receipts);

    public static Operation<Option<StageManifest>> ReadManifest(string manifestKey)
        => Blob.Read(manifestKey, static (_, content) => IO.liftAsync(async env => {
            await using MemoryStream buffer = new();
            await content.CopyToAsync(buffer, env.Token).ConfigureAwait(false);
            return buffer.ToArray();
        })).MapFin(found => found.Traverse(static bytes => StageManifest.Codec.Decode(new EncodedBytes(CodecKind.Json, bytes))).As());

    private static Fin<(string RelativeName, string DestinationKey)> RelativeEntry(FolderPath folder, FilePath path)
        => from inside in Fault.Unless(FolderPath.IsWithin(folder.To(), path.To()), DataReason.Invalid, (Folder: folder, Path: path))
           let relative = Path.GetRelativePath(folder.To(), path.To()).Replace(Path.DirectorySeparatorChar, '/').Replace(Path.AltDirectorySeparatorChar, '/')
           from parts in FolderAddress.Parts(relative)
           select (RelativeName: relative, DestinationKey: relative);

    private static Operation<Unit> StageWrite(StageEntry entry, StagedSource source)
        => new(Replay.Once, (target, scope, _) => target switch {
            FolderInterpreter folder => Scope.Writable(scope).Map(_ => folder.WriteStaged(entry, source).Map(IO.pure)),
            _ => source switch {
                StagedSource.Bytes { Data: var data, Headers: var headers } =>
                    WriteStagedBlob(target, scope, entry, new BlobSource.Bytes(data), headers),
                StagedSource.Writer { Encode: var encode, Headers: var headers } =>
                    WriteStagedBlob(target, scope, entry, new BlobSource.Writer(encode), headers),
                StagedSource.File { Path: var path, Headers: var headers } =>
                    WriteStagedBlob(target, scope, entry, new BlobSource.File(path), headers),
                StagedSource.Input { Open: var open, Headers: var headers } =>
                    WriteStagedBlob(
                        target,
                        scope,
                        entry,
                        new BlobSource.Writer(dest => open().Using(src => IO.liftAsync(env => src.CopyToAsync(dest, env.Token).ToUnit()))),
                        headers),
                StagedSource.PathWriter { Write: var write, Suffix: var suffix } =>
                    from writable in Scope.Writable(scope)
                    from supported in Blob.Streaming(target, scope, None)
                    from tempRoot in FolderPath.From(Path.GetTempPath())
                    let ext = (suffix | FileExtension.From(Path.GetExtension(entry.RelativeName)).ToOption()).IfNone(FilePublication.Temporary)
                    select FilePublication.ReserveScratchDir(tempRoot).Using(
                        scratchDir =>
                            from tempFile in IO.lift(FilePath.From(Path.Join(scratchDir.To(), Path.ChangeExtension(Path.GetRandomFileName(), ext.To()))))
                            from encoded in FilePublication.WritePath(tempFile, write, FileWriteMode.CreateNew, Durability.Atomic, suffix)
                            from uploaded in IO.lift(target.WriteBlob(new BlobTarget.Named(entry.StagedKey), new BlobSource.File(tempFile), new BlobHeaders(), None))
                                .Bind(static step => step.Flatten())
                            select unit,
                        static scratchDir => FilePublication.RemoveScratchDir(scratchDir).Uninterrupted).Map(IO.pure),
            },
        });

    private static Fin<IO<IO<Unit>>> WriteStagedBlob(StoreInterpreter target, Option<Scope> scope, StageEntry entry, BlobSource blobSource, Option<BlobHeaders> headers)
        => from writable in Scope.Writable(scope)
           from supported in Blob.Streaming(target, scope, Some(blobSource))
           from plan in target.WriteBlob(new BlobTarget.Named(entry.StagedKey), blobSource, headers.IfNone(static () => new BlobHeaders()), None)
           select plan.Map(static read => read.Map(static _ => unit));

    private static Seq<FolderPath> IntermediateFolders(FolderPath folder, FolderPath root)
        => folder == root || Path.GetDirectoryName(folder.To()) is not { Length: > 0 } parent
            ? []
            : folder.Cons(IntermediateFolders(FolderPath.Of(parent), root));

    private static IO<(FilePath Path, FileReceipt Receipt)> WriteDirectoryItem(FolderPath scratchDir, Seq<NamePart> parts, StagedItem item, DigestKind digest, Durability durability)
        => from path in IO.lift(scratchDir.File(parts))
           from created in FilePublication.OffUi(FilePublication.Answered(path.Folder, IO.lift(() => Directory.CreateDirectory(path.Folder))))
           from written in item.Source switch {
               StagedSource.Bytes { Data: var data } => FilePublication.Write(path, FilePublication.Writing(data), FileWriteMode.CreateNew, durability),
               StagedSource.Writer { Encode: var encode } => FilePublication.Write(path, encode, FileWriteMode.CreateNew, durability),
               StagedSource.Input { Open: var open } => FilePublication.Write(path,
                   dest => open().Using(src => IO.liftAsync(env => src.CopyToAsync(dest, env.Token).ToUnit())), FileWriteMode.CreateNew, durability),
               StagedSource.File { Path: var file } => FilePublication.Write(path,
                   dest => file.Opened().Bind(src => IO.liftAsync(env => src.CopyToAsync(dest, env.Token).ToUnit())).Bracket(), FileWriteMode.CreateNew, durability),
               StagedSource.PathWriter { Write: var write, Suffix: var suffix } => FilePublication.WritePath(path, write, FileWriteMode.CreateNew, durability, suffix),
           }
           from receipt in (
               from stream in use(() => path.OpenRead())
               from fileId in FilePublication.Identity(stream.SafeFileHandle, path)
               from hashed in FolderInterpreter.HashedStream(stream, digest)
               select new FileReceipt(item.DestinationKey, hashed.ByteCount, hashed.Digest, fileId)).Bracket()
           select (Path: path, Receipt: receipt);
}
