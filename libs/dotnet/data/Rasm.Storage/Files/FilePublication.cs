using System.ComponentModel;
using System.IO.Pipelines;
using Microsoft.Win32.SafeHandles;
using Rasm.Storage.Digests;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Durability {
    Atomic,
    Content,
    ContentAndDirectory,
}

internal sealed record FileClaim(IO<Unit> Undo, IO<Unit> Clear) {
    private static readonly Schedule s_held = Schedule.spaced(TimeSpan.FromMilliseconds(50)) | Schedule.recurs(20);

    internal static IO<FileClaim> Take(FilePath staged, FilePath target, FileWriteMode mode, Option<FilePath> rollback = default, IO<Unit>? unchanged = null)
        => NativeFiles.Answered(target, (unchanged ?? unitIO).Bind(_ => mode switch {
            FileWriteMode.CreateNew => Created(staged, target),
            FileWriteMode.Overwrite => rollback.Match(
                Some: kept => Replaced(staged, target, kept),
                None: () => Replaced(staged, target)),
        })).RetryWhile(s_held, HeldByReader).MapFail(error => HeldByReader(error) ? new StorageFailure(WriteDisposition.NotStarted, target, error) : error);

    private static bool HeldByReader(Error error)
        => StorageReason.Contended.IsCauseOf(error) || (OperatingSystem.IsWindows() && StorageReason.AccessDenied.IsCauseOf(error));

    private static IO<FileClaim> Created(FilePath staged, FilePath target)
        => IO.lift(() => NativeFiles.TryMoveNew(staged, target)).Bind(moved => moved
            ? IO.pure(new FileClaim(IO.lift(() => NativeFiles.Move(target, staged, FileWriteMode.CreateNew)), unitIO))
            : IO.lift(() => NativeFiles.LinkNew(staged, target)).Map(_ => new FileClaim(
                NativeFiles.Answered(target, IO.lift(() => File.Delete(target))),
                NativeFiles.Answered(staged, IO.lift(() => File.Delete(staged)))))
                | @catch(StorageReason.Unsupported.IsCauseOf, _ => Reserved(staged, target)));

    private static IO<FileClaim> Reserved(FilePath staged, FilePath target)
        => IO.lift(() => File.Open(target, FileMode.CreateNew).Dispose()).Using(_ => Replaced(staged, target),
                (_, result) => when(result.IsFail, IO.lift(() => File.Delete(target))).As())
            .Map(claim => claim with { Undo = IO.lift(() => NativeFiles.Move(target, staged, FileWriteMode.Overwrite)) });

    private static IO<FileClaim> Replaced(FilePath staged, FilePath target)
        => IO.lift(() => NativeFiles.Move(staged, target, FileWriteMode.Overwrite)).Map(static _ => new FileClaim(unitIO, unitIO));

    private static IO<FileClaim> Replaced(FilePath staged, FilePath target, FilePath kept)
        => IO.lift(() => File.Replace(staged, target, kept)).Map(_ => new FileClaim(
                NativeFiles.Answered(target, IO.lift(() => File.Replace(kept, target, staged))),
                NativeFiles.Answered(kept, IO.lift(() => File.Delete(kept)))))
            | @catch(static error => error.HasException<FileNotFoundException>(), _ => Created(staged, target));
}

public enum FileWriteMode {
    Overwrite,
    CreateNew,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DurabilityFlushes {
    extension(Durability durability) {
        internal IO<Unit> Flush(SafeFileHandle handle, object subject)
            => durability switch {
                Durability.Atomic => unitIO,
                Durability.Content or Durability.ContentAndDirectory => NativeFiles.OffUi(IO.lift(() => NativeFiles.Flush(handle, subject))),
            };

        internal IO<Unit> Flush(FilePath file)
            => durability switch {
                Durability.Atomic => unitIO,
                Durability.Content or Durability.ContentAndDirectory => NativeFiles.OffUi(NativeFiles.Answered(
                    file,
                    use(() => File.OpenHandle(
                            file,
                            FileMode.Open,
                            OperatingSystem.IsWindows() ? FileAccess.Write : FileAccess.Read,
                            FileShare.ReadWrite | FileShare.Delete))
                        .Bind(handle => IO.lift(() => NativeFiles.Flush(handle, file)))
                        .Bracket())),
            };

        internal IO<Unit> Flush(params Seq<FolderPath> folders)
            => when(durability is Durability.ContentAndDirectory && !OperatingSystem.IsWindows(),
                NativeFiles.OffUi(folders.Distinct().Map(static folder => IO.lift(() => NativeFiles.Flush(folder))).RunEvery())).As();
    }
}

public static class FilePublication {

    // --- [READS]

    public static IO<Option<T>> Read<T>(FilePath path, StoreCodec<T> codec)
        => NativeFiles.Answered(path, (use(path.OpenRead).Map(Some)
                | @catch(NativeFiles.Missing, static _ => IO.pure(Option<FileStream>.None)))
            .Bind(found => found.TraverseM(stream => codec.Read(stream)).As())
            .Bracket());

    public static IO<Option<(ulong VolumeId, ulong FileId)>> Identity(FilePath path, bool follow = false) => IO.lift(() => NativeFiles.Identity(path, follow));

    public static IO<Option<(ulong VolumeId, ulong FileId)>> Identity(SafeFileHandle handle, object subject) => IO.lift(() => NativeFiles.Identity(handle, subject));

    // --- [WRITES]

    public static IO<Unit> Write(FilePath path, Func<Stream, IO<Unit>> encode, FileWriteMode mode = FileWriteMode.Overwrite,
        Durability durability = Durability.ContentAndDirectory) => Together([(path, new BlobSource.Writer(encode))], mode, durability);

    public static IO<Unit> Write<T>(FilePath path, T value, StoreCodec<T> codec, FileWriteMode mode = FileWriteMode.Overwrite,
        Durability durability = Durability.ContentAndDirectory)
        => Write(path, stream => IO.lift(() => PipeWriter.Create(stream, new StreamPipeWriterOptions(leaveOpen: true)))
            .Using(writer => codec.Write(value, writer), static writer => IO.liftVAsync(() => writer.CompleteAsync().ToUnit())), mode, durability);

    public static IO<Unit> WritePath(FilePath path, Func<FilePath, IO<Unit>> encode, FileWriteMode mode = FileWriteMode.Overwrite,
        Durability durability = Durability.ContentAndDirectory, Option<FileExtension> suffix = default, PathOutput output = PathOutput.File)
        => Together([(path, new BlobSource.PathWriter(encode, suffix) { Output = output })], mode, durability);

    public static IO<Unit> Together(Seq<(FilePath Target, BlobSource Source)> files, FileWriteMode mode = FileWriteMode.CreateNew,
        Durability durability = Durability.ContentAndDirectory, Option<IO<Unit>> ready = default)
        => FileStage.Use(files.Map(static file => file.Target).Strict(), stage =>
            from staged in files.MapM(file => stage.Write(file.Target, file.Source).Map(path => (Staged: path, file.Target)))
            from siblings in stage.Siblings(staged.Map(static file => file.Staged))
            from prepared in ready.IfNone(unitIO)
            from published in Together(siblings + staged, mode, durability)
            select published);

    [Description("Writes a new folder of files, which appears with all of them or not at all")]
    public static IO<Seq<FileReceipt>> WriteDirectory(FolderPath target, Seq<(string Key, BlobSource Source)> files, Option<DigestKind> digest = default,
        Durability durability = Durability.ContentAndDirectory) {
        return from parsed in IO.lift(
                   from nonEmpty in Fault.Unless(!files.IsEmpty, StorageReason.Invalid, target)
                   from keys in files.Traverse(static file => FolderAddress.Parts(file.Key).Map(parts => (Parts: parts, file.Key, file.Source))).As()
                   let names = files.Map(static file => file.Key).ToFrozenSet(StringComparer.OrdinalIgnoreCase)
                   from unique in Fault.Unless(names.Count == files.Count, StorageReason.Invalid, target)
                   from noAncestors in files.Traverse(file => Fault.Unless(!FolderAddress.HasPrefixParent(file.Key, names), StorageReason.Invalid, file.Key)).As()
                   select keys)
               from parent in IO.lift(FolderPath.From(Path.GetDirectoryName(target.To()) ?? target.To()))
               from created in NativeFiles.OffUi(NativeFiles.Answered(parent, IO.lift(() => Directory.CreateDirectory(parent))))
               from receipts in FileStage.Reserved(parent).Using(
                   scratch =>
                       from staged in parsed.MapM(file => Written(scratch, file.Parts, file.Key, file.Source))
                       from distinct in DistinctDestinations(staged.Map(static row => row.Path))
                       from synced in durability.Flush(staged.Bind(row => Within(row.Path.Folder, scratch)))
                       from published in PublishDirectory(scratch, target, durability)
                       select staged.Map(static row => row.Receipt),
                   FileStage.Removed)
               select receipts;

        IO<(FilePath Path, FileReceipt Receipt)> Written(FolderPath scratch, Seq<NamePart> parts, string key, BlobSource source)
            => from path in IO.lift(scratch.File(parts))
               from written in Together([(path, source)], FileWriteMode.CreateNew, durability is Durability.Atomic ? Durability.Atomic : Durability.Content)
               from receipt in (
                   from stream in use(path.OpenRead)
                   from fileId in Identity(stream.SafeFileHandle, path)
                   from hashed in FolderEntries.HashedStream(stream, digest.IfNone(DigestKind.Xxh128))
                   select new FileReceipt(key, hashed.ByteCount, hashed.Digest, fileId)).Bracket()
               select (Path: path, Receipt: receipt);

        static Seq<FolderPath> Within(FolderPath folder, FolderPath root)
            => folder == root || Path.GetDirectoryName(folder.To()) is not { Length: > 0 } parent ? [] : folder.Cons(Within(FolderPath.Of(parent), root));
    }

    // --- [PUBLICATION]

    public static IO<Unit> Publish(FilePath staged, FilePath target, FileWriteMode mode = FileWriteMode.Overwrite, Durability durability = Durability.ContentAndDirectory)
        => Together([(staged, target)], mode, durability);

    public static IO<Unit> PublishDirectory(FolderPath staged, FolderPath target, Durability durability = Durability.ContentAndDirectory)
        => (from parents in IO.lift((FolderPath.From(Path.GetDirectoryName(staged.To()) ?? staged.To()),
                FolderPath.From(Path.GetDirectoryName(target.To()) ?? target.To())).Apply(static (source, destination) => (Source: source, Destination: destination)).As())
            from ready in durability.Flush(staged)
            from moved in NativeFiles.OffUi(IO.lift(() => NativeFiles.MoveNew(staged, target)))
            from durable in AfterClaim(durability.Flush(parents.Source, parents.Destination), target)
            select unit).Uninterrupted;

    public static IO<Unit> Together(Seq<(FilePath Staged, FilePath Target)> files, FileWriteMode mode = FileWriteMode.CreateNew,
        Durability durability = Durability.ContentAndDirectory)
        => (from inputs in NativeFiles.OffUi(files.MapM(static file => Identity(file.Staged)))
            let present = inputs.Somes()
            let staged = toHashSet(present)
            from validInputs in guard<Error>(staged.Count == present.Count, () => Fault.Of(StorageReason.Invalid, files))
            from stagedKeys in NativeFiles.OffUi(IO.lift(() => files.Traverse(static file => CanonicalKey(file.Staged)).As()))
            from distinct in DistinctDestinations(files.Map(static file => file.Target), Some(toHashSet(stagedKeys)), Some(staged))
            from claims in files.Map((file, index) => (File: file, Last: index == files.Count - 1)).FoldM(Seq<FileClaim>(), (held, row) =>
                Claimed(held, row.File, staged, row.Last, mode, durability))
            from cleared in AfterClaim(NativeFiles.OffUi(claims.Map(static claim => claim.Clear).RunEvery())
                .Ensuring(durability.Flush(files.Bind(static file => Seq(file.Staged.Folder, file.Target.Folder)))), files.Map(static file => file.Target))
            select unit).Uninterrupted;

    private static IO<Seq<FileClaim>> Claimed(Seq<FileClaim> held, (FilePath Staged, FilePath Target) file,
        HashSet<(ulong VolumeId, ulong FileId)> staged, bool last, FileWriteMode mode, Durability durability)
        => NativeFiles.Answered(file.Target,
                from target in NativeFiles.OffUi(Identity(file.Target, follow: true))
                from distinct in guard<Error>(!target.Exists(staged.Contains), () => Fault.Of(StorageReason.Invalid, file.Target))
                from flushed in durability.Flush(file.Staged)
                from rollback in mode is FileWriteMode.Overwrite && !last
                    ? IO.lift(() => FileStage.Unnamed(file.Target.Folder, FileStage.Temporary)).Map(Some)
                    : IO.pure(Option<FilePath>.None)
                from claim in NativeFiles.OffUi(FileClaim.Take(file.Staged, file.Target, mode, rollback))
                select held.Add(claim))
            .IfFail(error => NativeFiles.OffUi(held.Rev().Map(static claim => claim.Undo).RunEvery())
                .MapFail(rollback => new StorageFailure(WriteDisposition.Partial, file.Target, error + rollback))
                .Bind(_ => IO.fail<Seq<FileClaim>>(error)));

    internal static IO<Unit> PublishReady(FilePath staged, FilePath target, FileWriteMode mode, Durability durability, IO<Unit> unchanged, IO<Unit> refused,
        IO<Unit> accepted, object evidence)
        => NativeFiles.OffUi(FileClaim.Take(staged, target, mode, unchanged: unchanged))
            .Ensuring(outcome => when(outcome.IsFail, refused).As())
            .Bind(claim => AfterClaim(
                NativeFiles.OffUi(claim.Clear).Ensuring(durability.Flush(staged.Folder, target.Folder)).Bind(_ => accepted),
                evidence))
            .Uninterrupted;

    internal static IO<T> AfterClaim<T>(IO<T> remaining, object evidence)
        => remaining.MapFail(error => new StorageFailure(WriteDisposition.Committed, evidence, error));

    // --- [DESTINATIONS]

    public static IO<T> Serialized<T>(FolderAddress address, NamePart purpose, IO<T> body)
        => from gate in IO.lift(address.Staged<FolderPath>(purpose.To()))
           from confined in IO.lift(() => address.Confined(gate))
           from value in FolderLocks.Locked(gate, address, body)
           select value;

    internal static IO<Unit> DistinctDestinations(Seq<FilePath> targets, Option<HashSet<string>> forbiddenKeys = default,
        Option<HashSet<(ulong VolumeId, ulong FileId)>> forbiddenIds = default)
        => targets.IsEmpty
            ? unitIO
            : NativeFiles.OffUi(
                from canonical in IO.lift(() => targets.Traverse(CanonicalKey).As())
                let allKeys = canonical.ToFrozenSet(StringComparer.Ordinal)
                from noDuplicates in guard<Error>(allKeys.Count == canonical.Count, () => Fault.Of(StorageReason.Invalid, targets))
                from noOverlap in guard<Error>(!forbiddenKeys.Exists(keys => canonical.Exists(keys.Contains)), () => Fault.Of(StorageReason.Invalid, targets))
                from noAncestors in guard<Error>(!canonical.Exists(key => HasAncestorIn(key, allKeys)), () => Fault.Of(StorageReason.Invalid, targets))
                from identities in targets.MapM(static target => Identity(target, follow: true))
                let present = identities.Somes().Strict()
                let unique = toHashSet(present)
                from noAliased in guard<Error>(unique.Count == present.Count && !forbiddenIds.Exists(ids => present.Exists(ids.Contains)), () => Fault.Of(StorageReason.Invalid, targets))
                select unit);

    private static Fin<string> CanonicalKey(FilePath path)
        => FolderPath.Canonical(path.To()).Map(canonical => NativeFiles.CaseSensitive(path.Folder) ? canonical : canonical.ToUpperInvariant());

    private static bool HasAncestorIn(string key, FrozenSet<string> keys)
        => Path.GetDirectoryName(key) is { Length: > 0 } parent && !string.Equals(parent, key, StringComparison.Ordinal)
            && (keys.Contains(parent) || HasAncestorIn(parent, keys));
}
