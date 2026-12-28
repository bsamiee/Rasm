using System.Net.Mime;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class FolderStaging(FolderEntries files, AtomHashMap<FilePath, StageLock> stages) : StageBackend {
    private sealed record StageFiles(string Key, FolderPath Folder, FilePath Manifest, FilePath Complete, FilePath Lock) {
        internal IO<StageLock> Acquire => StageLock.TryAcquire(Lock, unlinkOnDispose: true);

        internal bool HasContent => Directory.Exists(Folder) || File.Exists(Manifest);

        internal bool Exists => HasContent || File.Exists(Lock) || File.Exists(Complete);

        internal Instant Modified
            => Directory.Exists(Folder)
                ? Directory.GetLastWriteTimeUtc(Folder).ToInstant()
                : Instant.Max(File.GetLastWriteTimeUtc(Manifest).ToInstant(), File.GetLastWriteTimeUtc(Lock).ToInstant());

        internal Fin<FilePath> PathOf(StageEntry entry) => FolderAddress.Parts(entry.RelativeName).Bind(Folder.File);

        internal FilePath Ledger(string relative) => FilePath.From(Path.Join(Folder.To(), FileStage.Temporary.To(), relative)).ThrowIfFail();
    }

    private static readonly StoreCodec<Map<string, Precondition>> s_claims
        = StoreCodec.Json<Map<string, Precondition>>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));

    private static readonly StoreCodec<FileReceipt> s_receipts = StoreCodec.Json<FileReceipt>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));

    protected override StringComparer EntryComparer => StringComparer.OrdinalIgnoreCase;

    // --- [LOCKS]

    protected override IO<T> Gate<T>(Guid stageId, string prefix, StageGate mode, IO<T> body)
        => from stage in IO.lift(Stage(stageId, prefix))
           from confined in IO.lift(() => Confined(stage))
           from result in NativeFiles.Answered(stage.Folder, FolderLocks.Serialized(stage.Lock.To(), mode switch {
               StageGate.Acquire => iff(IO.lift(() => stages.ContainsKey(stage.Lock)), body, Acquire(stage, body)).As(),
               StageGate.Hold => Held(stage, body),
               StageGate.Release => Held(stage, body).Ensuring(result => FolderLocks.Released(Unlocked(stage) >> FolderLocks.Vacated(files.Address, stage.Lock.Folder), result)),
           }))
           select result;

    private Fin<Unit> Confined(StageFiles stage)
        => (files.Address.Confined(stage.Folder), files.Address.Confined(stage.Manifest), files.Address.Confined(stage.Complete), files.Address.Confined(stage.Lock))
            .Apply(static (_, _, _, _) => unit).As();

    private IO<T> Acquire<T>(StageFiles stage, IO<T> body)
        => from scope in IO.env
           from created in NativeFiles.OffUi(IO.lift(() => Directory.CreateDirectory(stage.Folder)))
           from result in (
               from gate in stage.Acquire
               from tracked in IO.lift(() => stages.AddOrUpdate(stage.Lock, gate))
               from value in IO.liftVAsync(() => body.RunAsync(scope))
                   .IfFail(error => Unlocked(stage).MapFail(cleanup => error + cleanup).Bind(_ => IO.fail<T>(error)))
               select value).Uninterrupted
           select result;

    // --- [MANIFESTS]

    protected override Fin<Seq<StageEntry>> Validate(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => from stage in Stage(stageId, prefix)
           from staged in entries.Traverse(entry => Validated(stage, entry)).As()
           from noRelativeOverlap in NoAncestorCollision(staged.Map(static entry => entry.RelativeName), EntryComparer)
           from noDestinationOverlap in NoAncestorCollision(staged.Map(static entry => entry.DestinationKey), EntryComparer)
           select staged;

    private Fin<StageEntry> Validated(StageFiles stage, (string RelativeName, string DestinationKey) entry)
        => from source in FolderAddress.Parts(entry.RelativeName)
           from destination in files.Address.ResolvedFile(entry.DestinationKey)
           select new StageEntry(entry.RelativeName, $"{stage.Key}/{entry.RelativeName}", entry.DestinationKey);

    private static Fin<Unit> NoAncestorCollision(Seq<string> keys, StringComparer comparer) {
        FrozenSet<string> all = keys.ToFrozenSet(comparer);
        return keys.Traverse(key => Fault.Unless(!FolderAddress.HasPrefixParent(key, all), StorageReason.Invalid, key)).As().Map(static _ => unit);
    }

    protected override Fin<Unit> ValidateCondition(Option<Precondition> when) => Precondition.Revisioned(when);

    protected override Fin<Unit> ValidatePointer(StagePointer pointer, Seq<StageEntry> entries)
        => from separate in base.ValidatePointer(pointer, entries)
           from path in files.Address.ResolvedFile(pointer.Key)
           from allowed in ValidateCondition(pointer.Condition)
           from distinct in NoAncestorCollision(entries.Map(static entry => entry.DestinationKey).Add(pointer.Key), EntryComparer)
           select unit;

    protected override IO<Option<StageRecord>> Read(Guid stageId, string prefix)
        => from stage in IO.lift(Stage(stageId, prefix))
           from confined in IO.lift(() => Confined(stage))
           from complete in FilePublication.Read(stage.Complete, StageManifest.Codec)
           from found in complete.Match(Some: held => IO.pure(Some(held)), None: () => FilePublication.Read(stage.Manifest, StageManifest.Codec))
           from record in IO.lift(found.Traverse(manifest => Opened(stageId, prefix, stage, manifest)).As())
           select record;

    private Fin<StageRecord> Opened(Guid stageId, string prefix, StageFiles stage, StageManifest manifest)
        => from entries in Entries(stageId, prefix, manifest.Entries.Map(static row => (row.RelativeName, row.DestinationKey)))
               .MapFail(error => Fault.Of(StorageReason.Corrupt, manifest, inner: error))
           from allowed in ValidateCondition(manifest.State is StageState.Committed committed ? committed.Condition : None)
               .MapFail(error => Fault.Of(StorageReason.Corrupt, manifest, inner: error))
           from pointer in manifest.Pointer.Traverse(held => ValidatePointer(held, entries)).As()
               .MapFail(error => Fault.Of(StorageReason.Corrupt, manifest, inner: error))
           from valid in Fault.Unless(manifest.StageId == stageId && string.Equals(manifest.StagePrefix, prefix, StringComparison.Ordinal)
               && entries.AsEnumerable().SequenceEqual(manifest.Entries), StorageReason.Corrupt, manifest)
           select (StageRecord)Active(stage, manifest);

    private StageRecord.Active Active(StageFiles stage, StageManifest manifest)
        => new(manifest, manifest.State is StageState.Committed decision ? Some(Publish(stage, manifest, decision)) : None);

    protected override IO<StageRecord> Write(StageManifest manifest)
        => from stage in IO.lift(Stage(manifest.StageId, manifest.StagePrefix))
           from saved in FilePublication.Write(
               manifest.State is StageState.Published ? stage.Complete : stage.Manifest,
               manifest, StageManifest.Codec, manifest.State is StageState.Prepared ? FileWriteMode.CreateNew : FileWriteMode.Overwrite, files.Address.Durability)
           from touched in manifest.State is StageState.Published ? unitIO : NativeFiles.OffUi(IO.lift(() =>
               Directory.SetLastWriteTimeUtc(stage.Folder, File.GetLastWriteTimeUtc(stage.Manifest))))
           select (StageRecord)Active(stage, manifest);

    protected override IO<StageRecord> Decide(StageManifest decision)
        => decision.State is StageState.Committed intent
            ? from stage in IO.lift(Stage(decision.StageId, decision.StagePrefix))
              from targets in IO.lift(decision.Entries.Map(static entry => entry.DestinationKey).Concat(decision.Pointer.Map(static pointer => pointer.Key).ToSeq())
                  .Traverse(files.Address.ResolvedFile).As())
              from distinct in FilePublication.DistinctDestinations(targets)
              from entries in decision.Entries.Zip(intent.Receipts).MapM(row =>
                  from path in IO.lift(stage.PathOf(row.First))
                  from same in Owns(row.Second, path)
                  from sealedSource in IO.lift(Fault.Unless(same, StorageReason.Corrupt, path))
                  from claim in Observed(row.First.DestinationKey, intent.Condition)
                  select claim)
              from pointer in decision.Pointer.Traverse(held => Observed(held.Key, held.Condition)).As()
              let conditions = toMap(entries + pointer.ToSeq())
              from saved in FilePublication.Write(stage.Ledger(nameof(conditions)), conditions, s_claims, FileWriteMode.Overwrite, files.Address.Durability)
              from committed in Write(decision)
              select committed
            : IO.fail<StageRecord>(Fault.Of(StorageReason.Invalid, decision));

    private IO<(string Key, Precondition Condition)> Observed(string key, Option<Precondition> when)
        => from target in IO.lift(files.Address.ResolvedFile(key))
           from current in files.Entry(target)
               | @catch(error => when.IsNone && (error.HasException<UnauthorizedAccessException>() || StorageReason.AccessDenied.IsCauseOf(error))
                   && Directory.Exists(target), static _ => IO.pure(Option<SidecarEntry>.None))
           from condition in IO.lift(FolderEntries.Tested(when, current, key))
           select (key, current.Match<Precondition>(
               Some: held => new Precondition.Matching(held.Revision),
               None: static () => new Precondition.Absent()));

    protected override IO<Seq<FileReceipt>> SealEntries(Guid stageId, string prefix, Seq<StageEntry> entries, DigestKind digest)
        => from stage in IO.lift(Stage(stageId, prefix))
           from staged in IO.lift(entries.Traverse(entry => stage.PathOf(entry).Map(path => (Entry: entry, Path: path))).As())
           from receipts in staged.MapM(row => Sealed(row.Entry, row.Path, digest))
           from flushed in files.Address.Durability.Flush(staged.Map(static row => row.Path.Folder))
           select receipts;

    private IO<FileReceipt> Sealed(StageEntry entry, FilePath path, DigestKind digest)
        => (from confined in IO.lift(() => files.Address.Confined(path))
            from stream in use(path.OpenFlushable)
            from before in FilePublication.Identity(stream.SafeFileHandle, path)
            from identity in IO.lift(before.ToFin(Fault.Of(StorageReason.Invalid, path)))
            from sidecar in IO.lift(FolderEntries.Beside(path, FolderAddress.Meta)).Bind(files.Recorded)
            from metadata in sidecar.Traverse(held => held.Match(
                stream, RandomAccess.GetLength(stream.SafeFileHandle), File.GetLastWriteTimeUtc(stream.SafeFileHandle).Ticks, before)).As()
            from hashed in FolderEntries.HashedStream(stream, digest)
            from flushed in files.Address.Durability.Flush(stream.SafeFileHandle, path)
            from after in FilePublication.Identity(path, follow: false)
            from stable in IO.lift(Fault.Unless(
                before == after && RandomAccess.GetLength(stream.SafeFileHandle) == hashed.ByteCount,
                StorageReason.Corrupt,
                path))
            from stamp in files.Now
            select new FileReceipt(entry.DestinationKey, hashed.ByteCount, hashed.Digest, identity, files.Revised(hashed.Digest, stamp)) {
                Headers = metadata.Bind(static matched => matched.Map(static held => held.Headers)),
            }).Bracket();

    // --- [PUBLICATION]

    private IO<(Seq<FileReceipt> Receipts, Option<Revision> PointerRevision)> Publish(StageFiles stage, StageManifest manifest, StageState.Committed decision)
        => from conditions in FilePublication.Read(stage.Ledger("conditions"), s_claims).Map(static found => found.IfNone(default(Map<string, Precondition>)))
           from receipts in manifest.Entries.Zip(decision.Receipts).MapM(row =>
               PublishEntry(stage, row.First, row.Second, conditions.Find(row.First.DestinationKey) || decision.Condition))
           from pointer in manifest.Pointer.Traverse(held => PublishPointer(held, manifest with {
               State = new StageState.Published(receipts) { Condition = decision.Condition },
           }, conditions.Find(held.Key) || held.Condition)).As()
           select (Receipts: receipts, PointerRevision: pointer);

    private IO<FileReceipt> PublishEntry(StageFiles stage, StageEntry entry, FileReceipt receipt, Option<Precondition> when) {
        FilePath progress = stage.Ledger("receipts/" + entry.RelativeName);
        IO<Unit> remember = FilePublication.Write(progress, receipt, s_receipts, FileWriteMode.Overwrite, files.Address.Durability);
        return FilePublication.Read(progress, s_receipts).Bind(journal => journal.Match(
            Some: held => held == receipt ? IO.pure(held) : IO.fail<FileReceipt>(Fault.Of(StorageReason.Corrupt, entry.DestinationKey)),
            None: Place));

        IO<FileReceipt> Place()
            => from staged in IO.lift(stage.PathOf(entry))
               from destination in IO.lift(files.Address.ResolvedFile(entry.DestinationKey))
               from prior in Owns(receipt, destination)
               from landed in prior ? files.Landed(receipt, destination) : IO.pure(value: false)
               from published in landed
                   ? FilePublication.AfterClaim(files.Address.Durability.Flush(Seq(staged.Folder, destination.Folder)).Bind(_ => remember), receipt)
                   : Claim(staged, destination)
               select receipt;

        IO<Unit> Claim(FilePath staged, FilePath destination)
            => from owns in Owns(receipt, staged)
               from present in IO.lift(Fin<Unit> () => owns
                   ? unit
                   : new StorageFailure(WriteDisposition.Unknown, entry.DestinationKey, Fault.Of(StorageReason.Corrupt, staged)))
               from placed in files.Placed((staged, receipt.Digest, receipt.ByteCount), destination, files.Probed(Seq(destination)),
                   when, None, receipt.Headers.IfNone(static () => new BlobHeaders()), Some(receipt), _ => remember, entry.DestinationKey)
               select unit;
    }

    private IO<Revision> PublishPointer(StagePointer pointer, StageManifest payload, Option<Precondition> when)
        => from path in IO.lift(files.Address.ResolvedFile(pointer.Key))
           from current in files.Pinned(path, held => StageManifest.Codec.Read(held.Stream).Map(value => value == payload ? Some(held.Entry.Revision) : None)
               | @catch(StorageReason.Corrupt.IsCauseOf, static _ => IO.pure(Option<Revision>.None))).Map(static found => found.Flatten())
           from revision in current.Match(
               Some: held => FilePublication.AfterClaim(files.Address.Durability.Flush(path.Folder), (pointer.Key, Revision: held)).Map(_ => held),
               None: () =>
                   from bytes in IO.lift(StageManifest.Codec.Encode(payload))
                   from outcome in files.Digested(path.Folder, DigestKind.Xxh128, BlobSource.Writing(bytes.Bytes),
                       staged => files.Placed(staged, path, files.Probed(Seq(path)), when, None, new BlobHeaders(ContentType: MediaTypeNames.Application.Json),
                           key: pointer.Key, durable: true))
                   select outcome.Revision)
           select revision;

    private IO<bool> Owns(FileReceipt receipt, FilePath path)
        => IO.lift(() => files.Address.Confined(path)).Bind(_ => (
                from stream in use(path.OpenRead)
                from identity in FilePublication.Identity(stream.SafeFileHandle, path)
                let length = RandomAccess.GetLength(stream.SafeFileHandle)
                from verified in identity.IsSome && identity == receipt.FileId && length == receipt.ByteCount
                    ? receipt.VerifyBytes(stream)
                    : IO.pure(value: false)
                select verified).Bracket())
            | @catch(NativeFiles.Missing, static _ => IO.pure(value: false));

    // --- [CLEANUP]

    protected override IO<Unit> Cleanup(Guid stageId, string prefix)
        => from stage in IO.lift(Stage(stageId, prefix))
           from removed in FileStage.Removed(stage.Folder)
           from deleted in NativeFiles.OffUi(IO.lift(() => File.Delete(stage.Manifest)) | @catch(NativeFiles.Missing, static _ => IO.pure(unit)))
           from forgotten in Forgotten(stage)
           from flushed in files.Address.Durability.Flush(stage.Manifest.Folder)
           select unit;

    protected override IO<Seq<Guid>> DiscoverStale(string prefix, Option<Instant> cutoff)
        => from folder in IO.lift(files.Address.Staged<FolderPath>(prefix))
           from confined in IO.lift(() => files.Address.Confined(folder))
           from candidates in NativeFiles.OffUi(NativeFiles.Answered(folder, IO.lift(() => toSeq(Directory.EnumerateFileSystemEntries(folder))
                   .Choose(static entry => !string.Equals(Path.GetExtension(entry), FolderAddress.Complete, StringComparison.Ordinal)
                       && Guid.TryParseExact(Path.GetFileNameWithoutExtension(entry), "N", out Guid id) ? Some(id) : None)
                   .Distinct()
                   .Strict())
               | @catch(NativeFiles.Missing, static _ => IO.pure(Seq<Guid>()))))
           select candidates;

    protected override IO<Option<StageManifest>> Recovering(Guid stageId, string prefix, Option<Instant> cutoff, IO<Option<StageManifest>> body)
        => from stage in IO.lift(Stage(stageId, prefix))
           from confined in IO.lift(() => Confined(stage))
           from recovered in NativeFiles.Answered(stage.Folder, FolderLocks.Serialized(stage.Lock.To(),
               IO.lift(() => !stages.ContainsKey(stage.Lock) && stage.Exists && Stale(stage, cutoff))
                   .Bind(ready => ready ? Recover(stage, cutoff, body) : IO.pure(Option<StageManifest>.None))
                   .Ensuring(FolderLocks.Vacated(files.Address, stage.Lock.Folder))))
           select recovered;

    private static IO<Option<StageManifest>> Recover(StageFiles stage, Option<Instant> cutoff, IO<Option<StageManifest>> body)
        => (use(stage.Acquire).Map(Some)
            | @catch(static error => NativeFiles.Missing(error) || StorageReason.Contended.IsCauseOf(error), static _ => IO.pure(Option<StageLock>.None)))
            .Bind(lease => IO.lift(() => lease.IsSome && (!stage.HasContent || Stale(stage, cutoff)))
                .Bind(ready => ready ? body : IO.pure(Option<StageManifest>.None)))
            .Bracket();

    private static bool Stale(StageFiles stage, Option<Instant> cutoff) => cutoff.ForAll(limit => stage.Modified <= limit);

    // --- [STAGES]

    internal IO<Unit> Write(StageEntry entry, BlobSource source, BlobHeaders headers)
        => from path in IO.lift(FilePath.From(Path.Join(files.Address.Root.To(), entry.StagedKey)))
           from confined in IO.lift(() => files.Address.Confined(path))
           from written in source switch {
               BlobSource.Stored stored => IO.lift(files.Address.ResolvedFile(stored.Key))
                   .Bind(existing => files.ReadCopy(existing, stored.Key, (encode, inherited) => files.WithHeaders(path, encode, headers.Over(inherited)))),
               BlobSource.PathWriter native when headers != new BlobHeaders() => FileStage.Use(path, stage => stage.Write(path, native)
                   .Bind(staged => files.WithHeaders(path, BlobSource.Copy(() => IO.lift(staged.OpenRead)), headers))),
               BlobSource.Bytes or BlobSource.Writer or BlobSource.File or BlobSource.Input or BlobSource.PathWriter
                   => headers == new BlobHeaders() ? source.WriteTo(path, FileWriteMode.Overwrite, files.Contained)
                       : IO.lift(source.Encoder).Bind(encode => files.WithHeaders(path, encode, headers)),
           }
           select written;

    private Fin<StageFiles> Stage(Guid stageId, string prefix)
        => from path in files.Address.Staged<FilePath>($"{prefix}/{stageId:N}")
           from folder in FolderPath.From(path.To())
           from manifest in FolderEntries.Beside(path, FolderAddress.Manifest)
           from complete in FolderEntries.Beside(path, FolderAddress.Complete)
           from gate in FolderEntries.Beside(path, FolderAddress.Lock)
           select new StageFiles(Path.GetRelativePath(files.Address.Root, path).Replace(Path.DirectorySeparatorChar, '/'), folder, manifest, complete, gate);

    private IO<Unit> Forgotten(StageFiles stage)
        => files.Address.Owner switch {
            FolderOwner.Store => unitIO,
            FolderOwner.Caller => NativeFiles.OffUi(IO.lift(() => File.Delete(stage.Complete)) | @catch(NativeFiles.Missing, static _ => IO.pure(unit))),
        };

    private IO<T> Held<T>(StageFiles stage, IO<T> body)
        => iff(IO.lift(() => stages.ContainsKey(stage.Lock)),
            body,
            NativeFiles.OffUi(IO.lift(() => Directory.CreateDirectory(stage.Lock.Folder))).Bind(_ => stage.Acquire)
                .Using(_ => body, static (held, result) => FolderLocks.Released(IO.lift(held.Dispose), result))).As();

    private IO<Unit> Unlocked(StageFiles stage)
        => NativeFiles.OffUi(
            from held in IO.lift(() => stages.Find(stage.Lock))
            from removed in IO.lift(() => stages.Remove(stage.Lock))
            from disposed in held.Traverse(gate => IO.lift(gate.Dispose)).As()
            select unit);
}
