using System.Net.Mime;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Storage.Digests;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

public sealed record StageEntry(string RelativeName, string StagedKey, string DestinationKey);

public closed record StagedSource {
    public sealed record Bytes(ReadOnlyMemory<byte> Data, Option<BlobHeaders> Headers = default) : StagedSource;

    public sealed record Input(Func<IO<Stream>> Open, Option<BlobHeaders> Headers = default) : StagedSource;

    public sealed record Writer(Func<Stream, IO<Unit>> Encode, Option<BlobHeaders> Headers = default) : StagedSource;

    public sealed record File(FilePath Path, Option<BlobHeaders> Headers = default) : StagedSource;

    public sealed record PathWriter(Func<FilePath, IO<Unit>> Write, Option<FileExtension> Suffix = default) : StagedSource;

    internal T Lower<T>(Func<Func<Stream, IO<Unit>>, Option<BlobHeaders>, T> stream, Func<PathWriter, T> file)
        => this switch {
            Bytes { Data: var data, Headers: var headers } => stream(FilePublication.Writing(data), headers),
            Writer { Encode: var encode, Headers: var headers } => stream(encode, headers),
            Input { Open: var open, Headers: var headers } => stream(Copy(open), headers),
            File { Path: var path, Headers: var headers } => stream(destination => path.Opened().Bind(source => Copy(source, destination)).Bracket(), headers),
            PathWriter direct => file(direct),
        };

    internal IO<Unit> WriteTo(FilePath path, FileWriteMode mode, Durability durability)
        => Lower((encode, _) => FilePublication.Write(path, encode, mode, durability), native => FilePublication.WritePath(path, native.Write, mode, durability, native.Suffix));

    internal static Func<Stream, IO<Unit>> Copy(Func<IO<Stream>> open) => destination => open().Using(source => Copy(source, destination));

    private static IO<Unit> Copy(Stream source, Stream destination) => IO.liftAsync(env => source.CopyToAsync(destination, env.Token).ToUnit());
}

public sealed record StagedItem(string RelativeName, string DestinationKey, StagedSource Source);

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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StagedSet {
    public static Operation<StageManifest> Prepare(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => Operation.Write(Replay.Idempotent, target => target.PrepareStage(stageId, prefix, entries));

    public static Operation<Seq<StageManifest>> Recover(string prefix, NodaTime.Duration staleAfter, Option<Precondition> when = default, Option<Guid> stage = default)
        => Operation.Write(Replay.Idempotent, target => target.RecoverStages(prefix, staleAfter, when, stage));

    public static IO<StageManifest> PublishFiles(Store store, FolderPath folder, Guid stageId, string prefix,
        Seq<(FilePath Path, Func<FilePath, IO<Unit>> Write)> files, Func<StageManifest, IO<Unit>> checkpoint, Option<Precondition> condition = default)
        => from entries in IO.lift(files.Traverse(file => folder.RelativeKey(file.Path).Map(static key => (key, key))).As())
           from distinct in FilePublication.DistinctDestinations(files.Map(static file => file.Path))
           from published in Published(store, stageId, prefix, entries, DigestKind.Xxh128, Some(checkpoint), condition,
               prepared => files.Zip(prepared.Entries).IterM(row => Write(folder, row.Second, row.First.Write)))
           select published;

    public static IO<StageManifest> Publish(Store store, Guid stageId, string prefix, Seq<StagedItem> items, DigestKind digest,
        Option<Func<StageManifest, IO<Unit>>> checkpoint = default, Option<Precondition> condition = default)
        => Published(store, stageId, prefix, items.Map(static item => (item.RelativeName, item.DestinationKey)), digest, checkpoint, condition,
            prepared => items.Zip(prepared.Entries).IterM(row => store.Run(StageWrite(row.Second, row.First.Source))));

    private static IO<StageManifest> Published(Store store, Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries,
        DigestKind digest, Option<Func<StageManifest, IO<Unit>>> checkpoint, Option<Precondition> condition, Func<StageManifest, IO<Unit>> write)
        => from prepared in store.Run(Prepare(stageId, prefix, entries))
           from written in (checkpoint.Fold(unitIO, (_, save) => save(prepared)) >> write(prepared))
               | @catch(error => store.Run(prepared.Discard()).Uninterrupted.MapFail(cleanup => error + cleanup) >> IO.fail<Unit>(error))
           from sealedSet in store.Run(prepared.Seal(digest))
           from decided in checkpoint.Fold(unitIO, (_, save) => save(sealedSet))
           from committed in store.Run(sealedSet.Commit(condition))
           select committed;

    private static IO<Unit> Write(FolderPath folder, StageEntry entry, Func<FilePath, IO<Unit>> encode)
        => from staged in IO.lift(FilePath.From(Path.Join(folder.To(), entry.StagedKey)))
           from created in FilePublication.OffUi(FilePublication.Answered(staged.Folder, IO.lift(() => Directory.CreateDirectory(staged.Folder))))
           from produced in encode(staged)
           select unit;

    public static IO<Seq<FileReceipt>> PublishDirectory(FolderPath target, Seq<StagedItem> items, Option<DigestKind> digest = default,
        Durability durability = Durability.ContentAndDirectory) {
        DigestKind kind = digest.IfNone(DigestKind.Xxh128);
        Durability contentDurability = durability is Durability.Atomic ? Durability.Atomic : Durability.Content;
        return from valid in IO.lift(
                   from nonEmpty in Fault.Unless(!items.IsEmpty, StorageReason.Invalid, target)
                   from parsed in items.Traverse(item => FolderAddress.Parts(item.RelativeName).Map(parts => (Parts: parts, Item: item))).As()
                   let allNames = items.Map(static item => item.RelativeName).ToFrozenSet(StringComparer.OrdinalIgnoreCase)
                   from unique in Fault.Unless(allNames.Count == items.Count, StorageReason.Invalid, target)
                   from noAncestors in items.Traverse(item => Fault.Unless(!FolderAddress.HasPrefixParent(item.RelativeName, allNames), StorageReason.Invalid, item.RelativeName)).As()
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

    public static IO<(StageManifest Manifest, string Key, Revision Revision)> PublishManifest(Store store, Guid stageId, string prefix, string manifestKey, Seq<StagedItem> items, DigestKind digest,
        Option<Func<StageManifest, IO<Unit>>> checkpoint = default, Option<Precondition> manifestCondition = default) {
        string generation = $"{prefix}/{stageId:N}";
        Seq<StagedItem> versioned = items.Map(item => item with { DestinationKey = $"{generation}/{item.DestinationKey}" }).Strict();
        return from separate in guard<Error>(!string.Equals(manifestKey, generation, StringComparison.OrdinalIgnoreCase)
                   && !manifestKey.StartsWith(generation + '/', StringComparison.OrdinalIgnoreCase),
                   () => Fault.Of(StorageReason.Invalid, (Manifest: manifestKey, Generation: generation)))
               from committed in Publish(store, stageId, prefix, versioned, digest, checkpoint, new Precondition.Absent())
               from encoded in IO.lift(StageManifest.Codec.Encode(committed))
               from outcome in store.Run(Blob.Write(
                   new BlobTarget.Named(manifestKey),
                   new BlobSource.Bytes(encoded.Bytes),
                   new BlobHeaders(ContentType: MediaTypeNames.Application.Json),
                   manifestCondition))
               from revision in IO.lift(outcome.Value.Revision.ToFin(Fault.Of(StorageReason.Unreadable, manifestKey)))
               select (Manifest: committed, Key: manifestKey, Revision: revision);
    }

    public static Operation<Option<StageManifest>> ReadManifest(string manifestKey)
        => Blob.Read(manifestKey, static (_, content) => StageManifest.Codec.Read(content));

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
                    WriteStagedBlob(target, scope, entry, new BlobSource.Writer(StagedSource.Copy(open)), headers),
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
           from written in item.Source.WriteTo(path, FileWriteMode.CreateNew, durability)
           from receipt in (
               from stream in use(() => path.OpenRead())
               from fileId in FilePublication.Identity(stream.SafeFileHandle, path)
               from hashed in FolderInterpreter.HashedStream(stream, digest)
               select new FileReceipt(item.DestinationKey, hashed.ByteCount, hashed.Digest, fileId)).Bracket()
           select (Path: path, Receipt: receipt);
}
