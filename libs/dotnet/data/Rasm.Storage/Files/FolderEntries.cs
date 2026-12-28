using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SidecarEntry(Revision Revision, Option<int> SchemaVersion, Instant UpdatedAt, long ByteCount, long Written, ContentDigest Digest, BlobHeaders Headers) {
    public Option<(ulong VolumeId, ulong FileId)> FileId { get; init; }

    internal FileReceipt Receipt(string key) => new(key, ByteCount, Digest, FileId, Revision) { Headers = Some(Headers) };

    internal BlobMeta Describe(string key) => new(key, ByteCount, Some(Digest), Revision, UpdatedAt, Headers);

    internal FileStamp Stamp => new(FileId, ByteCount, new DateTime(Written, DateTimeKind.Utc));

    internal Stored<T> Describe<T>(string key, T value) => new(key, value, Revision, UpdatedAt, ByteCount, SchemaVersion);
}

internal sealed record Sidecar(SidecarEntry Current, Option<SidecarEntry> Prior) {
    internal static StoreCodec<Sidecar> Codec { get; } = StoreCodec.Json<Sidecar>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));

    internal IO<Option<SidecarEntry>> Match(FileStream stream, long bytes, long written, Option<(ulong VolumeId, ulong FileId)> actualId) {
        Seq<SidecarEntry> matches = Current.Cons(Prior.ToSeq()).Filter(entry => entry.ByteCount == bytes && entry.Written == written);
        return matches.IsEmpty
            ? IO.pure(Option<SidecarEntry>.None)
            : matches.Find(entry => NativeFiles.Same(entry.FileId, actualId))
                .Match(
                    Some: static entry => IO.pure(Some(entry)),
                    None: () => matches.Map(static entry => entry.Digest.Kind).Distinct().FoldM(
                        Option<SidecarEntry>.None,
                        (found, kind) => found.IsSome
                            ? IO.pure(found)
                            : FolderEntries.HashedStream(stream, kind)
                                .Map(hash => matches.Find(entry => entry.ByteCount == hash.ByteCount && entry.Digest == hash.Digest))));
    }
}

internal sealed class FolderEntries(FolderAddress address, IO<Instant> now, Option<Atom<(HashSet<FolderPath> Folders, Seq<object> Receipts)>> batch) {
    internal sealed record PinnedFile(FileStream Stream, SidecarEntry Entry, Option<(ulong VolumeId, ulong FileId)> FileId);

    internal FolderAddress Address { get; } = address;

    internal IO<Instant> Now { get; } = now;

    internal Durability Contained
        => Address.Durability switch {
            Durability.Atomic => Durability.Atomic,
            Durability.Content or Durability.ContentAndDirectory => Durability.Content,
        };

    private Durability Flushing => batch.IsSome ? Contained : Address.Durability;

    // --- [READS]

    internal IO<Option<PinnedFile>> OpenPinned(FilePath path)
        => (from confined in IO.lift(() => Address.Confined(path))
            from opened in NativeFiles.OffUi(IO.lift(path.OpenRead)).Transferring(stream =>
                from fileId in FilePublication.Identity(stream.SafeFileHandle, path)
                from entry in Metadata(path, stream, RandomAccess.GetLength(stream.SafeFileHandle), File.GetLastWriteTimeUtc(stream.SafeFileHandle), fileId)
                select new PinnedFile(stream, entry, fileId))
            select Some(opened))
            | @catch(NativeFiles.Missing, static _ => IO.pure(Option<PinnedFile>.None));

    internal IO<Option<T>> Pinned<T>(FilePath path, Func<PinnedFile, IO<T>> read)
        => OpenPinned(path).Using(found => found.Traverse(read).As(), ReleasePinned);

    internal static IO<Unit> ReleasePinned(Option<PinnedFile> file)
        => file.Match(Some: held => IO.liftVAsync(() => held.Stream.DisposeAsync().ToUnit()), None: static () => unitIO);

    internal IO<Option<SidecarEntry>> Entry(FilePath path) => Pinned(path, static held => IO.pure(held.Entry));

    private IO<SidecarEntry> Metadata(FilePath path, FileStream stream, long bytes, DateTime at, Option<(ulong VolumeId, ulong FileId)> fileId)
        => from meta in IO.lift(Beside(path, FolderAddress.Meta))
           from confined in IO.lift(() => Address.Confined(meta))
           from found in Recorded(meta)
           from matched in found.Match(Some: sidecar => sidecar.Match(stream, bytes, at.Ticks, fileId), None: static () => IO.pure(Option<SidecarEntry>.None))
           from entry in matched.Map(held => IO.pure(held with { FileId = fileId })).IfNone(() => HashedStream(stream, DigestKind.Xxh128).Map(hashed =>
               new SidecarEntry(Revision.Of(hashed.Digest), None, at.ToInstant(), hashed.ByteCount, at.Ticks, hashed.Digest, new BlobHeaders()) { FileId = fileId }))
           select entry;

    internal IO<Option<(FilePath Path, SidecarEntry Entry)>> Probed(Seq<FilePath> paths)
        => paths.FoldWhileM(Option<(FilePath Path, SidecarEntry Entry)>.None, (absent, path) => Entry(path).Map(found => found.Match(
            Some: entry => Next.Done<Option<(FilePath Path, SidecarEntry Entry)>, Option<(FilePath Path, SidecarEntry Entry)>>(Some((path, entry))),
            None: () => Next.Loop<Option<(FilePath Path, SidecarEntry Entry)>, Option<(FilePath Path, SidecarEntry Entry)>>(absent))));

    internal IO<T> ReadCopy<T>(FilePath path, string key, Func<Func<Stream, IO<Unit>>, BlobHeaders, IO<T>> consume)
        => Pinned(path, held => consume(CopiedVerified(held.Stream, held.Entry), held.Entry.Headers))
            .Bind(opened => IO.lift(opened.ToFin(Fault.Of(StorageReason.NotFound, key))));

    private static Func<Stream, IO<Unit>> CopiedVerified(FileStream source, SidecarEntry pinned)
        => destination => IO.lift(() => DigestStream.Verifying(source, pinned.Digest, pinned.ByteCount))
            .Using(verified => IO.lift(() => source.Position = 0)
                .Bind(_ => IO.liftAsync(env => verified.CopyToAsync(destination, env.Token).ToUnit()))
                .Bind(_ => IO.lift(verified.Complete()))
                .Map(static _ => unit));

    internal static IO<(ContentDigest Digest, long ByteCount)> HashedStream(FileStream stream, DigestKind digest)
        => from reset in IO.lift(() => stream.Position = 0)
           from hash in ContentDigest.Compute(digest, stream)
           let length = stream.Position
           from rewound in IO.lift(() => stream.Position = 0)
           select (Digest: hash, ByteCount: length);

    // --- [RECORDS]

    internal static Fin<Unit> Tested(Option<Precondition> when, Option<SidecarEntry> current, object subject)
        => when.Traverse(stated => stated.Met(current.Map(static entry => entry.Revision), subject)).As().Map(static _ => unit);

    internal static Fin<FilePath> Beside(FilePath path, string suffix) => FilePath.From(path.To() + suffix);

    internal IO<Option<Sidecar>> Recorded(FilePath meta)
        => Address.Owner switch {
            FolderOwner.Store => FilePublication.Read(meta, Sidecar.Codec),
            FolderOwner.Caller => IO.pure(Option<Sidecar>.None),
        };

    private IO<Unit> Record(FilePath meta, Sidecar sidecar)
        => Address.Owner switch {
            FolderOwner.Store => FilePublication.Write(meta, sidecar, Sidecar.Codec, FileWriteMode.Overwrite, Contained),
            FolderOwner.Caller => unitIO,
        };

    private IO<Unit> Unrecorded(FilePath meta)
        => Address.Owner switch {
            FolderOwner.Store => IO.lift(() => File.Delete(meta)),
            FolderOwner.Caller => unitIO,
        };

    internal Revision Revised(ContentDigest digest, Instant stamp)
        => Address.Owner switch {
            FolderOwner.Store => Revision.Next(stamp),
            FolderOwner.Caller => Revision.Of(digest),
        };

    internal IO<bool> Landed(FileReceipt receipt, FilePath destination)
        => Address.Owner switch {
            FolderOwner.Store => IO.lift(Beside(destination, FolderAddress.Meta)).Bind(Recorded).Map(sidecar =>
                sidecar.Exists(meta => receipt.Revision == Some(meta.Current.Revision) && NativeFiles.Same(receipt.FileId, meta.Current.FileId))),
            FolderOwner.Caller => IO.pure(value: true),
        };

    // --- [WRITES]

    internal IO<T> Digested<T>(FolderPath folder, DigestKind digest, Func<Stream, IO<Unit>> encode, Func<(FilePath Path, ContentDigest Digest, long ByteCount), IO<T>> publish)
        => IO.lift(() => Address.Confined(folder)).Bind(_ => NativeFiles.Answered(folder, FileStage.Use(folder, stage => stage.Encoded(folder, Address.Durability,
                stream => IO.lift(() => new DigestStream(stream, digest, leaveOpen: true)).Using(hashing =>
                    from written in encode(hashing)
                    from verified in hashing.Finish()
                    select (Digest: verified, ByteCount: hashing.Position)))
            .Bind(staged => publish((staged.Path, staged.Value.Digest, staged.Value.ByteCount))))));

    internal IO<Unit> WithHeaders(FilePath path, Func<Stream, IO<Unit>> encode, BlobHeaders headers)
        => Digested(path.Folder, DigestKind.Xxh128, encode, staged => Placed(
            staged, path, IO.pure(Option<(FilePath Path, SidecarEntry Entry)>.None), None, None, headers)).Map(static _ => unit);

    internal IO<SidecarEntry> Placed((FilePath Path, ContentDigest Digest, long ByteCount) staged, FilePath target, IO<Option<(FilePath Path, SidecarEntry Entry)>> current,
        Option<Precondition> when, Option<int> schemaVersion, BlobHeaders headers, Option<FileReceipt> seal = default,
        Func<SidecarEntry, IO<Unit>>? accepted = null, string? key = null, bool durable = false)
        => FolderLocks.Locked(
            target.Folder,
            Address,
            from found in current
            let prior = found.Map(static held => held.Entry)
            from tested in IO.lift(Tested(when, prior, target))
            from written in IO.lift(() => File.GetLastWriteTimeUtc(staged.Path).Ticks)
            from fileId in FilePublication.Identity(staged.Path)
            from valid in IO.lift(Fault.Unless(seal.ForAll(receipt => NativeFiles.Same(receipt.FileId, fileId)), StorageReason.Corrupt, staged.Path))
            from stamp in Now
            let revision = seal.Bind(static receipt => receipt.Revision).IfNone(() => Revised(staged.Digest, stamp))
            let entry = new SidecarEntry(revision, schemaVersion, stamp, staged.ByteCount, written, staged.Digest, headers) { FileId = fileId }
            let receipt = entry.Receipt(key ?? target.To())
            from meta in IO.lift(Beside(target, FolderAddress.Meta))
            from previousSidecar in Recorded(meta)
            from touched in Touched(target.Folder)
            from sidecar in Record(meta, new Sidecar(entry, prior))
            from content in FilePublication.PublishReady(
                    staged.Path,
                    target,
                    when.Exists(static held => held is Precondition.Absent) ? FileWriteMode.CreateNew : FileWriteMode.Overwrite,
                    durable || seal.IsSome ? Address.Durability : Flushing,
                    found.Filter(_ => when.Exists(static held => held is Precondition.Matching)).Match(Some: Unchanged, None: static () => unitIO),
                    Recorded(meta).Bind(held => held.Exists(latest => latest.Current.Revision == revision)
                        ? previousSidecar.Match(Some: kept => Record(meta, kept), None: () => NativeFiles.OffUi(Unrecorded(meta)))
                        : unitIO),
                    Touched(target.Folder, receipt).Bind(_ => accepted?.Invoke(entry) ?? unitIO),
                    receipt)
            from superseded in FilePublication.AfterClaim(found.Filter(held => held.Path != target)
                .Traverse(held => Deleted(held.Path).Bind(_ => Flushing.Flush(target.Folder))).As(), receipt)
            select entry);

    private static IO<Unit> Unchanged((FilePath Path, SidecarEntry Entry) held)
        => FileStamp.Of(held.Path).Bind(now => IO.lift(Fault.Unless(now == held.Entry.Stamp, StorageReason.Conflict, held.Path)));

    internal IO<bool> Removed(FolderPath folder, IO<Option<(FilePath Path, SidecarEntry Entry)>> current, Option<Precondition> when) {
        return IO.lift(() => Address.Confined(folder)).Bind(_ => FolderLocks.Locked(folder, Address,
            from found in current
            from tested in IO.lift(Tested(when, found.Map(static held => held.Entry), folder))
            from deleted in found.Traverse(Remove).As()
            select found.IsSome));

        IO<Unit> Remove((FilePath Path, SidecarEntry Entry) held)
            => Deleted(held.Path).Bind(_ => FilePublication.AfterClaim(Touched(folder, held.Path).Bind(_ => Flushing.Flush(folder)), held.Path));
    }

    private IO<Unit> Deleted(FilePath path)
        => NativeFiles.OffUi(IO.lift(() => File.Delete(path)).Bind(_ => FilePublication.AfterClaim(
            IO.lift(Beside(path, FolderAddress.Meta)).Bind(meta => Unrecorded(meta)), path)));

    private IO<Unit> Touched(FolderPath folder, object? receipt = null)
        => batch.Traverse(held => held.SwapIO(state => (state.Folders.TryAdd(folder), receipt is null ? state.Receipts : state.Receipts.Add(receipt))))
            .As().Map(static _ => unit);
}
