using NodaTime;
using Rasm.Traversals;

namespace Rasm.Data.Files;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class FolderInterpreter {
    private sealed record StageFiles(string Key, FolderPath Folder, FilePath Manifest, FilePath Lock) {
        private static readonly FileStreamOptions s_lease = new() {
            Mode = FileMode.OpenOrCreate,
            Access = FileAccess.ReadWrite,
            Share = FileShare.None,
            Options = FileOptions.DeleteOnClose,
        };

        internal IO<FileStream> Acquire => IO.lift(() => new FileStream(Lock, s_lease));

        internal bool HasContent => Directory.Exists(Folder) || File.Exists(Manifest);

        internal bool Exists => HasContent || File.Exists(Lock);

        internal Instant Modified
            => Directory.Exists(Folder)
                ? Directory.GetLastWriteTimeUtc(Folder).ToInstant()
                : Instant.Max(File.GetLastWriteTimeUtc(Manifest).ToInstant(), File.GetLastWriteTimeUtc(Lock).ToInstant());

        internal Fin<FilePath> PathOf(StageEntry entry) => FilePath.From(Path.Join(Folder.To(), entry.RelativeName));
    }

    private Fin<StageFiles> Stage(Guid stageId, string prefix)
        => from path in _address.Staged<FilePath>($"{prefix}/{stageId:N}")
           from folder in FolderPath.From(path.To())
           from manifest in Beside(path, FolderAddress.Manifest)
           from gate in Beside(path, FolderAddress.Lock)
           select new StageFiles(Path.GetRelativePath(_address.Root, path).Replace(Path.DirectorySeparatorChar, '/'), folder, manifest, gate);

    private IO<T> Held<T>(StageFiles stage, IO<T> body) => iff(IO.lift(() => _stages.ContainsKey(stage.Lock) || !stage.Exists), body, use(stage.Acquire).Bind(_ => body).Bracket()).As();

    private IO<Unit> Unlocked(StageFiles stage)
        => IO.lift(() => _stages.Find(stage.Lock).Iter(static gate => gate.Dispose()))
            .Bind(_ => IO.lift(() => _stages.Remove(stage.Lock)))
            .Map(static _ => unit);

    private sealed class FolderStaging(FolderInterpreter owner) : StageBackend {
        private const int WindowsSharingViolation = unchecked((int)0x80070020);
        private const int DarwinWouldBlock = 35;
        private const int LinuxWouldBlock = 11;

        protected override StringComparer EntryComparer => StringComparer.OrdinalIgnoreCase;

        protected override Fin<Seq<StageEntry>> Validate(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
            => owner.Stage(stageId, prefix).Bind(stage => entries.Traverse(entry => Validated(stage, entry)).As());

        private Fin<StageEntry> Validated(StageFiles stage, (string RelativeName, string DestinationKey) entry)
            => from source in FolderAddress.Segments(entry.RelativeName)
               from destination in owner._address.Resolved<FilePath>(entry.DestinationKey)
               select new StageEntry(entry.RelativeName, $"{stage.Key}/{entry.RelativeName}", entry.DestinationKey);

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
               from created in IO.lift(() => Directory.CreateDirectory(stage.Folder))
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
                   .MapFail(error => Fault.Of(DataReason.Corrupt, manifest, inner: error))
               from allowed in ValidateCondition(manifest.State is StageState.Committed committed ? committed.Condition : None)
                   .MapFail(error => Fault.Of(DataReason.Corrupt, manifest, inner: error))
               from valid in Fault.Unless(
                   manifest.StageId == stageId && string.Equals(manifest.StagePrefix, prefix, StringComparison.Ordinal) && entries == manifest.Entries,
                   DataReason.Corrupt,
                   manifest)
               select (StageRecord)new StageRecord.Active(manifest);

        protected override IO<StageRecord> Write(StageManifest manifest)
            => from stage in IO.lift(owner.Stage(manifest.StageId, manifest.StagePrefix))
               from saved in FilePublication.Write(
                   stage.Manifest, manifest, StageManifest.Codec, manifest.State is StageState.Prepared ? FileWriteMode.CreateNew : FileWriteMode.Overwrite, owner._address.Durability)
               from touched in IO.lift(() => Directory.SetLastWriteTimeUtc(stage.Folder, File.GetLastWriteTimeUtc(stage.Manifest)))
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
            => from confined in IO.lift(() => owner._address.Confined(path))
               from before in FilePublication.Identity(path)
               from identity in IO.lift(before.ToFin(Fault.Of(DataReason.NotFound, path)))
               from hashed in Hashed(path, digest)
               from flushed in FilePublication.Flushed(path, owner._address.Durability)
               from after in FilePublication.Identity(path)
               from stable in IO.lift(Fault.Unless(before == after, DataReason.Corrupt, path))
               from stamp in owner.Now
               select new FileReceipt(entry.DestinationKey, hashed.ByteCount, hashed.Digest, identity, Revision.Next(stamp));

        protected override IO<Seq<(StageEntry Entry, FileReceipt Receipt)>> VerifyEntries(StageManifest manifest, Seq<FileReceipt> receipts, Option<Precondition> when)
            => from stage in IO.lift(owner.Stage(manifest.StageId, manifest.StagePrefix))
               from pending in manifest.Entries.Zip(receipts).MapM(row => Verify(stage, manifest.State, row.First, row.Second, when))
               select pending.Somes();

        private IO<Option<(StageEntry Entry, FileReceipt Receipt)>> Verify(StageFiles stage, StageState state, StageEntry entry, FileReceipt receipt, Option<Precondition> when)
            => from destination in IO.lift(owner._address.Resolved<FilePath>(entry.DestinationKey))
               from staged in IO.lift(stage.PathOf(entry))
               from published in state is StageState.Committed ? Owns(receipt, destination) : IO.pure(value: false)
               from result in published ? IO.pure(Option<(StageEntry Entry, FileReceipt Receipt)>.None) : Pending(entry, receipt, staged, destination, when)
               select result;

        private IO<Option<(StageEntry Entry, FileReceipt Receipt)>> Pending(StageEntry entry, FileReceipt receipt, FilePath staged, FilePath destination, Option<Precondition> when)
            => from current in owner.Entry(destination)
               from ready in Owns(receipt, staged)
               from valid in IO.lift((Tested(when, current, destination), Fault.Unless(ready, DataReason.Corrupt, staged)).Apply(static (_, _) => unit).As())
               select Some((Entry: entry, Receipt: receipt));

        private IO<bool> Owns(FileReceipt receipt, FilePath path)
            => from confined in IO.lift(() => owner._address.Confined(path))
               from identity in FilePublication.Identity(path)
               from owned in identity.IsSome && identity == receipt.FileId
                   ? Hashed(path, receipt.Digest.Kind).Map(held => held.ByteCount == receipt.ByteCount && held.Digest == receipt.Digest)
                       | @catch(FilePublication.Missing, static _ => IO.pure(value: false))
                   : IO.pure(value: false)
               select owned;

        protected override IO<Seq<FileReceipt>> PublishEntries(StageManifest manifest, Seq<(StageEntry Entry, FileReceipt Receipt)> pending, Option<Precondition> when)
            => manifest.State switch {
                StageState.Committed { Receipts: var receipts } =>
                    from stage in IO.lift(owner.Stage(manifest.StageId, manifest.StagePrefix))
                    from placed in owner.Batched(scoped => pending.MapM(row => scoped.Publish(stage, row.Entry, row.Receipt, when)))
                    select receipts,
                StageState.Prepared or StageState.Sealed => IO.fail<Seq<FileReceipt>>(Fault.Of(DataReason.PreconditionFailed, manifest)),
            };

        // --- [RECOVERY]

        protected override IO<Unit> Cleanup(Guid stageId, string prefix)
            => from stage in IO.lift(owner.Stage(stageId, prefix))
               from removed in IO.lift(() => Directory.Delete(stage.Folder, recursive: true)) | @catch(FilePublication.Missing, static _ => IO.pure(unit))
               from deleted in IO.lift(() => File.Delete(stage.Manifest)) | @catch(FilePublication.Missing, static _ => IO.pure(unit))
               from flushed in FilePublication.Flushed(stage.Manifest.Folder, owner._address.Durability)
               select unit;

        protected override IO<Seq<Guid>> DiscoverStale(string prefix, Option<Instant> cutoff)
            => from folder in IO.lift(owner._address.Staged<FolderPath>(prefix))
               from confined in IO.lift(() => owner._address.Confined(folder))
               from candidates in FilePublication.Answered(folder, IO.lift(() => toSeq(Directory.EnumerateFileSystemEntries(folder))
                       .Choose(static entry => Guid.TryParseExact(Path.GetFileNameWithoutExtension(entry), "N", out Guid id) ? Some(id) : None)
                       .Distinct()
                       .Strict())
                   | @catch(FilePublication.Missing, static _ => IO.pure(Seq<Guid>())))
               select candidates;

        protected override IO<Option<StageManifest>> Recovering(Guid stageId, string prefix, Option<Instant> cutoff, IO<Option<StageManifest>> body)
            => from stage in IO.lift(owner.Stage(stageId, prefix))
               from confined in IO.lift(() => Confined(stage))
               from recovered in FilePublication.Answered(stage.Folder, Serialized(stage.Lock.To(),
                   from ready in IO.lift(() => !owner._stages.ContainsKey(stage.Lock) && stage.Exists && Stale(stage, cutoff))
                   from result in ready ? Recover(stage, cutoff, body) : IO.pure(Option<StageManifest>.None)
                   select result))
               select recovered;

        private static IO<Option<StageManifest>> Recover(StageFiles stage, Option<Instant> cutoff, IO<Option<StageManifest>> body)
            => (from lease in use(stage.Acquire).Map(Some)
                    | @catch(static error => FilePublication.Missing(error) || Contended(error), static _ => IO.pure(Option<FileStream>.None))
                from ready in IO.lift(() => lease.IsSome && (!stage.HasContent || Stale(stage, cutoff)))
                from recovered in ready ? body : IO.pure(Option<StageManifest>.None)
                select recovered).Bracket();

        private static bool Stale(StageFiles stage, Option<Instant> cutoff) => cutoff.ForAll(limit => stage.Modified <= limit);

        private static bool Contended(Error error)
            => error.Exception.Exists(static thrown => thrown is IOException failure && failure.HResult == (OperatingSystem.IsWindows()
                ? WindowsSharingViolation
                : OperatingSystem.IsMacOS() ? DarwinWouldBlock : LinuxWouldBlock));
    }

    private IO<SidecarEntry> Publish(StageFiles stage, StageEntry entry, FileReceipt receipt, Option<Precondition> when)
        => from staged in IO.lift(stage.PathOf(entry))
           from destination in IO.lift(_address.Resolved<FilePath>(entry.DestinationKey))
           from confined in IO.lift(() => _address.Confined(destination.Folder))
           from placed in Placed((staged, receipt.Digest, receipt.ByteCount), destination, Probed(Seq(destination), identity), when, None, new BlobHeaders(), Some(receipt))
           select placed;
}
