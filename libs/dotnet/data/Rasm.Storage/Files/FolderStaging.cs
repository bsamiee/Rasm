using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class StageLock : IDisposable {
    private static readonly FileStreamOptions s_windowsLease = new() {
        Mode = FileMode.OpenOrCreate,
        Access = FileAccess.ReadWrite,
        Share = FileShare.None,
        Options = FileOptions.DeleteOnClose,
    };

    private static readonly FileStreamOptions s_unixLease = new() {
        Mode = FileMode.OpenOrCreate,
        Access = FileAccess.ReadWrite,
        Share = FileShare.None,
    };

    private readonly FilePath _path;
    private readonly FileStream _stream;
    private readonly bool _unlinkOnDispose;
    private int _disposed;

    private StageLock(FilePath path, FileStream stream, bool unlinkOnDispose)
        => (_path, _stream, _unlinkOnDispose) = (path, stream, unlinkOnDispose);

    internal static IO<StageLock> TryAcquire(FilePath path, bool unlinkOnDispose)
        => FilePublication.OffUi(FilePublication.Answered(path,
            OperatingSystem.IsWindows()
                ? IO.lift(() => new StageLock(path, new FileStream(path, unlinkOnDispose ? s_windowsLease : s_unixLease), unlinkOnDispose: false))
                : +Monad.recur(0, attempt => attempt >= 32
                    ? IO.fail<Next<int, StageLock>>(Fault.Of(StorageReason.Contended, path))
                    : (from stream in use(() => new FileStream(path, s_unixLease))
                       from handleId in FilePublication.Identity(stream.SafeFileHandle, path)
                       from pathId in FilePublication.Identity(path, follow: false)
                       select (Stream: stream, Matched: handleId.IsSome && handleId == pathId))
                      .BracketFail()
                      .Bind(opened => opened.Matched
                          ? IO.pure(Next.Done<int, StageLock>(new StageLock(path, opened.Stream, unlinkOnDispose)))
                          : IO.lift(opened.Stream.Dispose).Map(_ => Next.Loop<int, StageLock>(attempt + 1))))));

    internal static IO<StageLock> WaitAcquire(FilePath path, bool unlinkOnDispose)
        => +Monad.recur(5, delayMs => TryAcquire(path, unlinkOnDispose)
            .Map(Next.Done<int, StageLock>)
            | @catch(StorageReason.Contended.IsCauseOf, _ => IO.liftAsync(env => Task.Delay(delayMs, env.Token).ToUnit())
                .Map(_ => Next.Loop<int, StageLock>(int.Min(delayMs * 2, 50)))));

    public void Dispose() {
        if (Interlocked.Exchange(ref _disposed, 1) is not 0)
            return;

        try {
            if (_unlinkOnDispose && !OperatingSystem.IsWindows()) {
                Fin<Option<(ulong VolumeId, ulong FileId)>> handleId = FilePublication.HandleIdentity(_stream.SafeFileHandle, _path);
                Fin<Option<(ulong VolumeId, ulong FileId)>> pathId = FilePublication.PathIdentity(_path, follow: false);
                Option<(ulong VolumeId, ulong FileId)> held = handleId.IfFail(None);
                Option<(ulong VolumeId, ulong FileId)> linked = pathId.IfFail(None);
                if (held.IsSome && held == linked)
                    try {
                        File.Delete(_path);
                    } catch (FileNotFoundException) {
                    } catch (DirectoryNotFoundException) {
                    }
            }
        } finally {
            _stream.Dispose();
        }
    }
}

internal sealed partial class FolderInterpreter {
    private sealed record StageFiles(string Key, FolderPath Folder, FilePath Manifest, FilePath Lock) {
        internal IO<StageLock> Acquire => StageLock.TryAcquire(Lock, unlinkOnDispose: true);

        internal bool HasContent => Directory.Exists(Folder) || File.Exists(Manifest);

        internal bool Exists => HasContent || File.Exists(Lock);

        internal Instant Modified
            => Directory.Exists(Folder)
                ? Directory.GetLastWriteTimeUtc(Folder).ToInstant()
                : Instant.Max(File.GetLastWriteTimeUtc(Manifest).ToInstant(), File.GetLastWriteTimeUtc(Lock).ToInstant());

        internal Fin<FilePath> PathOf(StageEntry entry) => FolderAddress.Parts(entry.RelativeName).Bind(Folder.File);
    }

    private Fin<StageFiles> Stage(Guid stageId, string prefix)
        => from path in _address.Staged<FilePath>($"{prefix}/{stageId:N}")
           from folder in FolderPath.From(path.To())
           from manifest in Beside(path, FolderAddress.Manifest)
           from gate in Beside(path, FolderAddress.Lock)
           select new StageFiles(Path.GetRelativePath(_address.Root, path).Replace(Path.DirectorySeparatorChar, '/'), folder, manifest, gate);

    private IO<T> Held<T>(StageFiles stage, IO<T> body) => iff(IO.lift(() => _stages.ContainsKey(stage.Lock) || !stage.Exists), body, use(stage.Acquire).Bind(_ => body).Bracket()).As();

    private IO<Unit> Unlocked(StageFiles stage)
        => FilePublication.OffUi(IO.lift(() => _stages.Find(stage.Lock).Iter(static gate => gate.Dispose()))
            .Bind(_ => IO.lift(() => _stages.Remove(stage.Lock)))
            .Map(static _ => unit));

    private sealed class FolderStaging(FolderInterpreter owner) : StageBackend {
        protected override StringComparer EntryComparer => StringComparer.OrdinalIgnoreCase;

        protected override Fin<Seq<StageEntry>> Validate(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
            => from stage in owner.Stage(stageId, prefix)
               from staged in entries.Traverse(entry => Validated(stage, entry)).As()
               from noRelativeOverlap in NoAncestorCollision(staged.Map(static entry => entry.RelativeName), EntryComparer)
               from noDestinationOverlap in NoAncestorCollision(staged.Map(static entry => entry.DestinationKey), EntryComparer)
               select staged;

        private Fin<StageEntry> Validated(StageFiles stage, (string RelativeName, string DestinationKey) entry)
            => from source in FolderAddress.Parts(entry.RelativeName)
               from destination in owner._address.ResolvedFile(entry.DestinationKey)
               select new StageEntry(entry.RelativeName, $"{stage.Key}/{entry.RelativeName}", entry.DestinationKey);

        private static Fin<Unit> NoAncestorCollision(Seq<string> keys, StringComparer comparer) {
            FrozenSet<string> all = keys.ToFrozenSet(comparer);
            return keys.Traverse(key => Fault.Unless(!FolderAddress.HasPrefixParent(key, all), StorageReason.Invalid, key)).As().Map(static _ => unit);
        }

        protected override Fin<Unit> ValidateCondition(Option<Precondition> when) => Precondition.Revisioned(when);

        protected override IO<T> Gate<T>(Guid stageId, string prefix, StageGate mode, IO<T> body)
            => from stage in IO.lift(owner.Stage(stageId, prefix))
               from confined in IO.lift(() => Confined(stage))
               from result in FilePublication.Answered(stage.Folder, Serialized(stage.Lock.To(), mode switch {
                   StageGate.Acquire => iff(IO.lift(() => owner._stages.ContainsKey(stage.Lock)), body, Acquire(stage, body)).As(),
                   StageGate.Hold => owner.Held(stage, body),
                   StageGate.Release => owner.Held(stage, body).Bind(value => owner.Unlocked(stage).Uninterrupted.Map(_ => value)),
               }))
               select result;

        private Fin<Unit> Confined(StageFiles stage)
            => (owner._address.Confined(stage.Folder), owner._address.Confined(stage.Manifest), owner._address.Confined(stage.Lock)).Apply(static (_, _, _) => unit).As();

        private IO<T> Acquire<T>(StageFiles stage, IO<T> body)
            => from scope in IO.env
               from created in FilePublication.OffUi(IO.lift(() => Directory.CreateDirectory(stage.Folder)))
               from result in (
                   from gate in stage.Acquire
                   from tracked in IO.lift(() => owner._stages.AddOrUpdate(stage.Lock, gate))
                   from value in IO.liftVAsync(() => body.RunAsync(scope))
                       .IfFail(error => owner.Unlocked(stage).MapFail(cleanup => error + cleanup).Bind(_ => IO.fail<T>(error)))
                   select value).Uninterrupted
               select result;

        protected override IO<Option<StageRecord>> Read(Guid stageId, string prefix)
            => from stage in IO.lift(owner.Stage(stageId, prefix))
               from found in FilePublication.Read(stage.Manifest, StageManifest.Codec)
               from record in IO.lift(found.Traverse(manifest => Opened(stageId, prefix, manifest)).As())
               select record;

        private Fin<StageRecord> Opened(Guid stageId, string prefix, StageManifest manifest)
            => from entries in Entries(stageId, prefix, manifest.Entries.Map(static row => (row.RelativeName, row.DestinationKey)))
                   .MapFail(error => Fault.Of(StorageReason.Corrupt, manifest, inner: error))
               from allowed in ValidateCondition(manifest.State is StageState.Committed committed ? committed.Condition : None)
                   .MapFail(error => Fault.Of(StorageReason.Corrupt, manifest, inner: error))
               from valid in Fault.Unless(
                   manifest.StageId == stageId && string.Equals(manifest.StagePrefix, prefix, StringComparison.Ordinal) && entries == manifest.Entries,
                   StorageReason.Corrupt,
                   manifest)
               select (StageRecord)new StageRecord.Active(manifest);

        protected override IO<StageRecord> Write(StageManifest manifest)
            => from stage in IO.lift(owner.Stage(manifest.StageId, manifest.StagePrefix))
               from destinations in IO.lift(manifest.Entries.Traverse(entry => owner._address.ResolvedFile(entry.DestinationKey)).As())
               from distinct in FilePublication.DistinctDestinations(destinations)
               from saved in FilePublication.Write(
                   stage.Manifest, manifest, StageManifest.Codec, manifest.State is StageState.Prepared ? FileWriteMode.CreateNew : FileWriteMode.Overwrite, owner._address.Durability)
               from touched in FilePublication.OffUi(IO.lift(() => Directory.SetLastWriteTimeUtc(stage.Folder, File.GetLastWriteTimeUtc(stage.Manifest))))
               select (StageRecord)new StageRecord.Active(manifest);

        // --- [SEALS]

        protected override IO<Seq<FileReceipt>> SealEntries(Guid stageId, string prefix, Seq<StageEntry> entries, DigestKind digest)
            => from stage in IO.lift(owner.Stage(stageId, prefix))
               from staged in IO.lift(entries.Traverse(entry => Located(stage, entry)).As())
               from receipts in staged.MapM(row => Sealed(row.Entry, row.Path, digest))
               from flushed in FilePublication.Flushed(staged.Map(static row => row.Path.Folder), owner._address.Durability)
               select receipts;

        private static Fin<(StageEntry Entry, FilePath Path)> Located(StageFiles stage, StageEntry entry) => stage.PathOf(entry).Map(path => (Entry: entry, Path: path));

        private IO<FileReceipt> Sealed(StageEntry entry, FilePath path, DigestKind digest)
            => (from confined in IO.lift(() => owner._address.Confined(path))
                from stream in use(path.OpenFlushable)
                from before in FilePublication.Identity(stream.SafeFileHandle, path)
                from identity in IO.lift(before.ToFin(Fault.Of(StorageReason.Invalid, path)))
                from sidecar in IO.lift(Beside(path, FolderAddress.Meta)).Bind(static meta => FilePublication.Read(meta, Sidecar.Codec))
                from metadata in sidecar.Traverse(held => held.Match(
                    stream, RandomAccess.GetLength(stream.SafeFileHandle), File.GetLastWriteTimeUtc(stream.SafeFileHandle).Ticks, before)).As()
                from hashed in HashedStream(stream, digest)
                from flushed in FilePublication.FlushHandle(stream.SafeFileHandle, path, owner._address.Durability)
                from after in FilePublication.Identity(path, follow: false)
                from stable in IO.lift(Fault.Unless(
                    before == after && RandomAccess.GetLength(stream.SafeFileHandle) == hashed.ByteCount,
                    StorageReason.Corrupt,
                    path))
                from stamp in owner.Now
                select new FileReceipt(entry.DestinationKey, hashed.ByteCount, hashed.Digest, identity, Revision.Next(stamp)) {
                    Headers = metadata.Bind(static matched => matched.Map(static held => held.Headers)),
                }).Bracket();

        protected override IO<Seq<(StageEntry Entry, FileReceipt Receipt)>> VerifyEntries(StageManifest manifest, Seq<FileReceipt> receipts, Option<Precondition> when)
            => from stage in IO.lift(owner.Stage(manifest.StageId, manifest.StagePrefix))
               from pending in manifest.Entries.Zip(receipts).MapM(row => Verify(stage, manifest.State, row.First, row.Second, when))
               select pending.Somes();

        private IO<Option<(StageEntry Entry, FileReceipt Receipt)>> Verify(StageFiles stage, StageState state, StageEntry entry, FileReceipt receipt, Option<Precondition> when)
            => from destination in IO.lift(owner._address.ResolvedFile(entry.DestinationKey))
               from staged in IO.lift(stage.PathOf(entry))
               from published in state is StageState.Committed ? Owns(receipt, destination) : IO.pure(value: false)
               from result in published ? IO.pure(Option<(StageEntry Entry, FileReceipt Receipt)>.None) : Pending(entry, receipt, staged, destination, when)
               select result;

        private IO<Option<(StageEntry Entry, FileReceipt Receipt)>> Pending(StageEntry entry, FileReceipt receipt, FilePath staged, FilePath destination, Option<Precondition> when)
            => from ready in Owns(receipt, staged)
               from valid in guard<Error>(ready, () => Fault.Of(StorageReason.Corrupt, staged))
               from condition in when.Traverse(stated => owner.Entry(destination)
                   .Bind(current => IO.lift(stated.Met(current.Map(static held => held.Revision), destination)))).As()
               select Some((Entry: entry, Receipt: receipt));

        private IO<bool> Owns(FileReceipt receipt, FilePath path)
            => IO.lift(() => owner._address.Confined(path)).Bind(_ => (
                    from stream in use(() => path.OpenRead())
                    from identity in FilePublication.Identity(stream.SafeFileHandle, path)
                    let length = RandomAccess.GetLength(stream.SafeFileHandle)
                    from verified in identity.IsSome && identity == receipt.FileId && length == receipt.ByteCount
                        ? receipt.VerifyBytes(stream)
                        : IO.pure(value: false)
                    select verified).Bracket())
                | @catch(FilePublication.Missing, static _ => IO.pure(value: false));

        protected override IO<Seq<FileReceipt>> PublishEntries(StageManifest manifest, Seq<(StageEntry Entry, FileReceipt Receipt)> pending, Option<Precondition> when)
            => manifest.State switch {
                StageState.Committed { Receipts: var receipts } =>
                    from stage in IO.lift(owner.Stage(manifest.StageId, manifest.StagePrefix))
                    from placed in owner.Batched(scoped => pending.MapM(row => scoped.Publish(stage, row.Entry, row.Receipt, when)))
                    select receipts,
                StageState.Prepared or StageState.Sealed => IO.fail<Seq<FileReceipt>>(Fault.Of(StorageReason.PreconditionFailed, manifest)),
            };

        // --- [RECOVERY]

        protected override IO<Unit> Cleanup(Guid stageId, string prefix)
            => from stage in IO.lift(owner.Stage(stageId, prefix))
               from removed in FilePublication.RemoveScratchDir(stage.Folder)
               from deleted in FilePublication.OffUi(IO.lift(() => File.Delete(stage.Manifest)) | @catch(FilePublication.Missing, static _ => IO.pure(unit)))
               from flushed in FilePublication.Flushed(stage.Manifest.Folder, owner._address.Durability)
               select unit;

        protected override IO<Seq<Guid>> DiscoverStale(string prefix, Option<Instant> cutoff)
            => from folder in IO.lift(owner._address.Staged<FolderPath>(prefix))
               from confined in IO.lift(() => owner._address.Confined(folder))
               from candidates in FilePublication.OffUi(FilePublication.Answered(folder, IO.lift(() => toSeq(Directory.EnumerateFileSystemEntries(folder))
                       .Choose(static entry => Guid.TryParseExact(Path.GetFileNameWithoutExtension(entry), "N", out Guid id) ? Some(id) : None)
                       .Distinct()
                       .Strict())
                   | @catch(FilePublication.Missing, static _ => IO.pure(Seq<Guid>()))))
               select candidates;

        protected override IO<Option<StageManifest>> Recovering(Guid stageId, string prefix, Option<Instant> cutoff, IO<Option<StageManifest>> body)
            => from stage in IO.lift(owner.Stage(stageId, prefix))
               from confined in IO.lift(() => Confined(stage))
               from recovered in FilePublication.Answered(stage.Folder, Serialized(stage.Lock.To(),
                   IO.lift(() => !owner._stages.ContainsKey(stage.Lock) && stage.Exists && Stale(stage, cutoff))
                       .Bind(ready => ready ? Recover(stage, cutoff, body) : IO.pure(Option<StageManifest>.None))))
               select recovered;

        private static IO<Option<StageManifest>> Recover(StageFiles stage, Option<Instant> cutoff, IO<Option<StageManifest>> body)
            => (use(stage.Acquire).Map(Some)
                | @catch(static error => FilePublication.Missing(error) || StorageReason.Contended.IsCauseOf(error), static _ => IO.pure(Option<StageLock>.None)))
                .Bind(lease => IO.lift(() => lease.IsSome && (!stage.HasContent || Stale(stage, cutoff)))
                    .Bind(ready => ready ? body : IO.pure(Option<StageManifest>.None)))
                .Bracket();

        private static bool Stale(StageFiles stage, Option<Instant> cutoff) => cutoff.ForAll(limit => stage.Modified <= limit);
    }

    private IO<SidecarEntry> Publish(StageFiles stage, StageEntry entry, FileReceipt receipt, Option<Precondition> when)
        => from staged in IO.lift(stage.PathOf(entry))
           from destination in IO.lift(_address.ResolvedFile(entry.DestinationKey))
           from confined in IO.lift(() => _address.Confined(destination))
           from placed in Placed((staged, receipt.Digest, receipt.ByteCount), destination, Probed(Seq(destination), identity), when, None,
               receipt.Headers.IfNone(static () => new BlobHeaders()), Some(receipt))
           select placed;
}
