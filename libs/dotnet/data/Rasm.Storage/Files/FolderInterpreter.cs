using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Storage.Documents;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed partial class FolderInterpreter : StoreInterpreter {
    private readonly record struct BlobDestination(string Key, FolderPath Folder, Option<FilePath> Named, DigestKind Digest);

    private sealed record PinnedFile(FileStream Stream, SidecarEntry Entry, Option<(ulong VolumeId, ulong FileId)> FileId);

    private static readonly Atom<HashMap<string, (Lazy<SemaphoreSlim> Gate, int Users)>> s_gates = Atom(HashMap<string, (Lazy<SemaphoreSlim> Gate, int Users)>());

    private readonly FolderAddress _address;
    private readonly FolderQueues _queues;
    private readonly AtomHashMap<FilePath, StageLock> _stages;
    private readonly Option<Atom<(HashSet<FolderPath> Folders, Seq<object> Receipts)>> _batch;

    internal FolderInterpreter(IO<Instant> now, FolderAddress address, AtomHashMap<FilePath, StageLock> stages, Option<Atom<(HashSet<FolderPath> Folders, Seq<object> Receipts)>> batch)
        : base(now) {
        (_address, _stages, _batch) = (address, stages, batch);
        _queues = new FolderQueues(address, now);
        Staging = new FolderStaging(this);
    }

    protected internal override StageBackend Staging { get; }

    protected internal override StoreCapabilities Capabilities
        => StoreCapabilities.Batch
            | StoreCapabilities.BatchMatching
            | StoreCapabilities.BatchStreams
            | StoreCapabilities.Documents
            | StoreCapabilities.DeleteDocument
            | StoreCapabilities.Blobs
            | StoreCapabilities.Stages
            | StoreCapabilities.Queues
            | StoreCapabilities.Maintain
            | StoreCapabilities.Watch
            | StoreCapabilities.ReadyWatch;

    private Durability Contained
        => _address.Durability switch {
            Durability.Atomic => Durability.Atomic,
            Durability.Content or Durability.ContentAndDirectory => Durability.Content,
        };

    private Durability Flushing => _batch.IsSome ? Contained : _address.Durability;

    public override ValueTask DisposeAsync() {
        _ = _batch.IsNone ? _stages.Values.Iter(static gate => gate.Dispose()) : unit;
        return base.DisposeAsync();
    }

    // --- [SCOPES]

    protected internal override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<Execution<TResult>>> plan)
        => scope is Scope.Batch
            ? Batched(scoped => IO.lift(() => plan(scoped)).Bind(static execution => execution.Submit())).Flatten()
            : IO.fail<TResult>(Fault.Of(StorageReason.Unsupported, scope));

    private IO<T> Batched<T>(Func<FolderInterpreter, IO<T>> staged)
        => IO.lift(static () => Atom((Folders: HashSet<FolderPath>(), Receipts: Seq<object>())))
            .Bind(touched => staged(new FolderInterpreter(Now, _address, _stages, Some(touched)))
                .MapFail(error => StorageFailure.Interrupted(touched.Value.Receipts, error))
                .Ensuring(touched.ValueIO.Bind(held => FilePublication.Flushed(toSeq(held.Folders), _address.Durability)
                    .MapFail(error => StorageFailure.After(held.Receipts, error)))));

    private IO<Unit> Touched(FolderPath folder, object? receipt = null)
        => _batch.Traverse(held => held.SwapIO(state => (state.Folders.TryAdd(folder), receipt is null ? state.Receipts : state.Receipts.Add(receipt))))
            .As().Map(static _ => unit);

    // --- [DOCUMENTS]

    protected internal override Fin<Execution<Option<Stored<EncodedBytes>>>> GetDocument(string collection, string key)
        => _address.Documents(collection, key).Map(rows => Execution.Direct(FilePublication.Answered(key,
            rows.FoldM(
                Option<Stored<EncodedBytes>>.None,
                (found, row) => found.IsSome
                    ? IO.pure(found)
                    : Pinned(row.Path, held => ReadDocument(key, row.Kind, row.Path, held.Stream, held.Entry)))
            | @catch(FilePublication.Missing, static _ => IO.pure(Option<Stored<EncodedBytes>>.None)))));

    protected internal override Fin<Execution<Revision>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => from rows in _address.Documents(collection, key)
           let target = rows.First(row => row.Kind == content.Kind).Path
           let current = Probed(rows.Map(static row => row.Path))
           select Execution.Direct(FilePublication.Answered(target, Digested(
                       target.Folder,
                       DigestKind.Xxh128,
                       FilePublication.Writing(content.Bytes),
                       staged => Placed(staged, target, current, when, version, new BlobHeaders())))
                   .Map(static entry => entry.Revision),
               revision => (Key: key, Revision: revision));

    protected internal override Fin<Execution<bool>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => _address.Documents(collection, key).Map(rows => Execution.Direct(
            FilePublication.Answered(key, Removed(rows[0].Path.Folder, Probed(rows.Map(static row => row.Path)), when)), _ => (collection, key)));

    protected internal override Fin<Execution<Seq<Stored<Unit>>>> ListDocuments(string collection, Page page)
        => _address.ResolvedFolder(collection).Map(folder => Execution.Direct(Documents(folder, page, static (key, _, _, _, held) => IO.pure(held.Describe(key, unit)))));

    protected internal override Fin<Execution<Seq<Stored<EncodedBytes>>>> ListDocumentValues(string collection, Page page)
        => _address.ResolvedFolder(collection).Map(folder => Execution.Direct(Documents(folder, page, ReadDocument)));

    private static IO<Stored<EncodedBytes>> ReadDocument(string key, CodecKind kind, FilePath path, FileStream content, SidecarEntry entry)
        => from reset in IO.lift(() => content.Position = 0)
           from bytes in IO.lift(() => new byte[entry.ByteCount])
           from filled in IO.liftVAsync(env => content.ReadExactlyAsync(bytes, env.Token).ToUnit())
           from same in guard<Error>(
               RandomAccess.GetLength(content.SafeFileHandle) == entry.ByteCount && ContentDigest.Compute(entry.Digest.Kind, bytes) == entry.Digest,
               () => Fault.Of(StorageReason.Contended, (Path: path, entry.Revision)))
           select entry.Describe(key, new EncodedBytes(kind, bytes));

    // --- [BLOBS]

    protected internal override Fin<Execution<Option<BlobMeta>>> HeadBlob(string key)
        => _address.ResolvedFile(key).Map(path => Execution.Direct(FilePublication.Answered(key, Entry(path).Map(found => found.Map(held => held.Describe(key))))));

    protected internal override Fin<Execution<Option<(BlobMeta Meta, Stream Content)>>> ReadBlob(string key, BlobRead read, Option<Revision> revision = default)
        => _address.ResolvedFile(key).Map(path => Execution.Direct(FilePublication.Answered(key, OpenPinned(path)
            .Transferring(found => found.Traverse(held => OpenStream(key, read, revision, held.Stream, held.Entry)).As(), ReleasePinned)
            | @catch(FilePublication.Missing, static _ => IO.pure(Option<(BlobMeta Meta, Stream Content)>.None)))));

    internal Fin<Execution<bool>> ConfirmBlob(FileReceipt receipt)
        => _address.ResolvedFile(receipt.Key).Map(path => Execution.Direct(FilePublication.Answered(receipt.Key,
            IO.lift(() => _address.Confined(path)).Bind(_ => use(path.OpenRead)
                .Bind(content => RandomAccess.GetLength(content.SafeFileHandle) == receipt.ByteCount ? receipt.VerifyBytes(content) : IO.pure(value: false))
                .Bracket())
            | @catch(FilePublication.Missing, static _ => IO.pure(value: false)))));

    private static IO<(BlobMeta Meta, Stream Content)> OpenStream(string key, BlobRead read, Option<Revision> revision, FileStream content, SidecarEntry held)
        => from matched in IO.lift(Fault.Unless(revision.ForAll(expected => expected == held.Revision), StorageReason.Conflict, (Key: key, Expected: revision, held.Revision)))
           from current in revision.IsNone ? unitIO : HashedStream(content, held.Digest.Kind)
               .Bind(actual => IO.lift(Fault.Unless(actual.Digest == held.Digest && actual.ByteCount == held.ByteCount, StorageReason.Conflict, (Key: key, Revision: revision))))
           from offset in IO.lift(Fin<long> () => read switch {
               BlobRead.Range { Offset: var start } when start >= held.ByteCount => Fault.Of(StorageReason.RangeNotSatisfiable, (Key: key, Offset: start, held.ByteCount)),
               BlobRead.Range { Offset: var start } => start,
               BlobRead.Full or BlobRead.Verified => 0L,
           })
           from positioned in IO.lift(() => content.Position = offset)
           select (Meta: held.Describe(key), Content: read is BlobRead.Range { Length: var length }
               ? length.Fold<Stream>(content, static (opened, count) => new RangeStream(opened, count))
               : content);

    protected internal override Fin<Execution<WriteOutcome<FileReceipt>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => from destination in target switch {
            BlobTarget.Named named => _address.ResolvedFile(named.Key).Map(path => new BlobDestination(named.Key, path.Folder, Some(path), DigestKind.Xxh128)),
            BlobTarget.ContentAddressed addressed => _address.ResolvedFolder(addressed.Prefix).Map(folder => new BlobDestination(addressed.Prefix, folder, None, addressed.Digest)),
        }
           from write in PlanWrite(destination, source, headers, when)
           select Execution.Direct(write, static outcome => outcome.Value);

    private Fin<IO<WriteOutcome<FileReceipt>>> PlanWrite(BlobDestination destination, BlobSource source, BlobHeaders headers, Option<Precondition> when) {
        return source switch {
            BlobSource.Stored stored => _address.ResolvedFile(stored.Key).Map(path => ReadCopy(path, stored.Key, (encode, inherited) => Write(encode, headers.Over(inherited)))),
            BlobSource.Bytes or BlobSource.Writer or BlobSource.File or BlobSource.Input or BlobSource.PathWriter => source.Encoder.Map(encode => Write(encode, headers)),
        };

        IO<WriteOutcome<FileReceipt>> Write(Func<Stream, IO<Unit>> encode, BlobHeaders effective)
            => FilePublication.Answered(destination.Folder, Digested(destination.Folder, destination.Digest, encode, staged =>
                destination.Named.Match(
                    Some: path => At(destination.Key, path, staged, when, effective),
                    None: () => {
                        string hex = staged.Digest.Hex;
                        string key = $"{destination.Key}/{hex}";
                        return IO.lift(FilePath.From(Path.Join(destination.Folder.To(), hex))).Bind(path =>
                            At(key, path, staged, Some<Precondition>(new Precondition.Absent()), effective)
                            | @catch(StorageReason.Taken.IsCauseOf, error => Deduplicated(path, key, staged, error)));
                    })));

        IO<WriteOutcome<FileReceipt>> At(string key, FilePath path, (FilePath Path, ContentDigest Digest, long ByteCount) staged,
            Option<Precondition> condition, BlobHeaders effective)
            => Placed(staged, path, Probed(Seq(path)), condition, None, effective, key: key)
                .Map<WriteOutcome<FileReceipt>>(entry => new WriteOutcome<FileReceipt>.Created(entry.Receipt(key)));
    }

    protected internal override Fin<Execution<bool>> DeleteBlob(string key, Option<Precondition> when)
        => _address.ResolvedFile(key).Map(path => Execution.Direct(
            FilePublication.Answered(key, Removed(path.Folder, Probed(Seq(path)), when)), _ => key));

    // --- [QUEUES]

    protected internal override Fin<Execution<WriteOutcome<WorkId>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<Dedupe> dedupe) => _queues.Enqueue(queue, partition, data, priority, maxAttempts, delay, dedupe);

    protected internal override Fin<Execution<Seq<Lease<EncodedBytes, EncodedBytes>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count,
        Option<string> partition, Option<int> maxActive) => _queues.Lease(queue, worker, lease, count, partition, maxActive);

    protected internal override Fin<Execution<LeaseTransition>> ApplyLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => _queues.Apply(queue, id, token, action);

    protected internal override Fin<Execution<bool>> Release(string queue, WorkId id, ReleaseAction action) => _queues.Release(queue, id, action);

    protected internal override Fin<Execution<Seq<WorkItem<EncodedBytes, EncodedBytes>>>> Inspect(string queue, WorkFilter where) => _queues.Inspect(queue, where);

    protected internal override Fin<Execution<Seq<MaintenanceStep>>> Maintain(MaintenanceMode mode, Retention retention) => _queues.Maintain(mode, retention);

    // --- [ENTRIES]

    private static Fin<Unit> Tested(Option<Precondition> when, Option<SidecarEntry> current, object subject)
        => when.Traverse(stated => stated.Met(current.Map(static entry => entry.Revision), subject)).As().Map(static _ => unit);

    private static Fin<FilePath> Beside(FilePath path, string suffix) => FilePath.From(path.To() + suffix);

    internal static IO<(ContentDigest Digest, long ByteCount)> HashedStream(FileStream stream, DigestKind digest)
        => from reset in IO.lift(() => stream.Position = 0)
           from hash in ContentDigest.Compute(digest, stream)
           let length = stream.Position
           from rewound in IO.lift(() => stream.Position = 0)
           select (Digest: hash, ByteCount: length);

    private IO<Option<PinnedFile>> OpenPinned(FilePath path)
        => (from confined in IO.lift(() => _address.Confined(path))
            from opened in FilePublication.OffUi(IO.lift(path.OpenRead)).Transferring(stream =>
                from fileId in FilePublication.Identity(stream.SafeFileHandle, path)
                from entry in Metadata(path, stream, RandomAccess.GetLength(stream.SafeFileHandle), File.GetLastWriteTimeUtc(stream.SafeFileHandle), fileId)
                select new PinnedFile(stream, entry, fileId))
            select Some(opened))
            | @catch(FilePublication.Missing, static _ => IO.pure(Option<PinnedFile>.None));

    private IO<Option<T>> Pinned<T>(FilePath path, Func<PinnedFile, IO<T>> read)
        => OpenPinned(path).Using(found => found.Traverse(read).As(), ReleasePinned);

    private static IO<Unit> ReleasePinned(Option<PinnedFile> file)
        => file.Match(Some: held => IO.liftVAsync(() => held.Stream.DisposeAsync().ToUnit()), None: static () => unitIO);

    private IO<Option<SidecarEntry>> Entry(FilePath path) => Pinned(path, static held => IO.pure(held.Entry));

    private IO<SidecarEntry> Metadata(FilePath path, FileStream stream, long bytes, DateTime at, Option<(ulong VolumeId, ulong FileId)> fileId)
        => from meta in IO.lift(Beside(path, FolderAddress.Meta))
           from confined in IO.lift(() => _address.Confined(meta))
           from found in Recorded(meta)
           from matched in found.Match(Some: sidecar => sidecar.Match(stream, bytes, at.Ticks, fileId), None: static () => IO.pure(Option<SidecarEntry>.None))
           from entry in matched.Map(static held => IO.pure(held)).IfNone(() => HashedStream(stream, DigestKind.Xxh128).Map(hashed =>
               new SidecarEntry(Revision.Of(hashed.Digest), None, at.ToInstant(), hashed.ByteCount, at.Ticks, hashed.Digest, new BlobHeaders()) { FileId = fileId }))
           select entry;

    private IO<Option<Sidecar>> Recorded(FilePath meta)
        => _address.Owner switch {
            FolderOwner.Store => FilePublication.Read(meta, Sidecar.Codec),
            FolderOwner.Caller => IO.pure(Option<Sidecar>.None),
        };

    private IO<Unit> Record(FilePath meta, Sidecar sidecar)
        => _address.Owner switch {
            FolderOwner.Store => FilePublication.Write(meta, sidecar, Sidecar.Codec, FileWriteMode.Overwrite, Contained),
            FolderOwner.Caller => unitIO,
        };

    private IO<Unit> Unrecorded(FilePath meta)
        => _address.Owner switch {
            FolderOwner.Store => IO.lift(() => File.Delete(meta)),
            FolderOwner.Caller => unitIO,
        };

    private Revision Revised(ContentDigest digest, Instant stamp)
        => _address.Owner switch {
            FolderOwner.Store => Revision.Next(stamp),
            FolderOwner.Caller => Revision.Of(digest),
        };

    private IO<bool> Landed(FileReceipt receipt, FilePath destination)
        => _address.Owner switch {
            FolderOwner.Store => IO.lift(Beside(destination, FolderAddress.Meta)).Bind(Recorded).Map(sidecar =>
                sidecar.Exists(meta => receipt.Revision == Some(meta.Current.Revision) && receipt.FileId == meta.Current.FileId)),
            FolderOwner.Caller => IO.pure(value: true),
        };

    private IO<Option<(FilePath Path, SidecarEntry Entry)>> Probed(Seq<FilePath> paths)
        => paths.FoldWhileM(Option<(FilePath Path, SidecarEntry Entry)>.None, (absent, path) => Entry(path).Map(found => found.Match(
            Some: entry => Next.Done<Option<(FilePath Path, SidecarEntry Entry)>, Option<(FilePath Path, SidecarEntry Entry)>>(Some((path, entry))),
            None: () => Next.Loop<Option<(FilePath Path, SidecarEntry Entry)>, Option<(FilePath Path, SidecarEntry Entry)>>(absent))));

    // --- [WRITES]

    internal IO<Unit> WriteStaged(StageEntry entry, BlobSource source, BlobHeaders headers)
        => from path in IO.lift(FilePath.From(Path.Join(_address.Root.To(), entry.StagedKey)))
           from confined in IO.lift(() => _address.Confined(path))
           from written in source switch {
               BlobSource.Stored stored => IO.lift(_address.ResolvedFile(stored.Key))
                   .Bind(existing => ReadCopy(existing, stored.Key, (encode, inherited) => WithHeaders(path, encode, headers.Over(inherited)))),
               BlobSource.PathWriter native when headers != new BlobHeaders() =>
                   FilePublication.CapturePath(path.Folder, (native.Suffix | path.Extension).IfNone(FilePublication.Temporary), Contained, native.Write,
                       staged => WithHeaders(path, BlobSource.Copy(() => IO.lift(staged.OpenRead)), headers)),
               BlobSource.Bytes or BlobSource.Writer or BlobSource.File or BlobSource.Input or BlobSource.PathWriter
                   => headers == new BlobHeaders() ? source.WriteTo(path, FileWriteMode.Overwrite, Contained)
                       : IO.lift(source.Encoder).Bind(encode => WithHeaders(path, encode, headers)),
           }
           select written;

    private IO<Unit> WithHeaders(FilePath path, Func<Stream, IO<Unit>> encode, BlobHeaders headers)
        => Digested(path.Folder, DigestKind.Xxh128, encode, staged => Placed(
            staged, path, IO.pure(Option<(FilePath Path, SidecarEntry Entry)>.None), None, None, headers)).Map(static _ => unit);

    private IO<T> ReadCopy<T>(FilePath path, string key, Func<Func<Stream, IO<Unit>>, BlobHeaders, IO<T>> consume)
        => Pinned(path, held => consume(CopiedVerified(held.Stream, held.Entry), held.Entry.Headers))
            .Bind(opened => IO.lift(opened.ToFin(Fault.Of(StorageReason.NotFound, key))));

    private static Func<Stream, IO<Unit>> CopiedVerified(FileStream source, SidecarEntry pinned)
        => destination => IO.lift(() => DigestStream.Verifying(source, pinned.Digest, pinned.ByteCount))
            .Using(verified => IO.lift(() => source.Position = 0)
                .Bind(_ => IO.liftAsync(env => verified.CopyToAsync(destination, env.Token).ToUnit()))
                .Bind(_ => IO.lift(verified.Complete()))
                .Map(static _ => unit));

    private IO<Unit> Deleted(FilePath path)
        => FilePublication.OffUi(IO.lift(() => File.Delete(path)).Bind(_ => FilePublication.AfterClaim(
            IO.lift(Beside(path, FolderAddress.Meta)).Bind(meta => Unrecorded(meta)), path)));

    private IO<T> Digested<T>(FolderPath folder, DigestKind digest, Func<Stream, IO<Unit>> encode, Func<(FilePath Path, ContentDigest Digest, long ByteCount), IO<T>> publish)
        => IO.lift(() => _address.Confined(folder)).Bind(_ => FilePublication.Staged(
            folder,
            _address.Durability,
            stream => IO.lift(() => new DigestStream(stream, digest, leaveOpen: true)).Using(hashing =>
                from written in encode(hashing)
                from verified in hashing.Finish()
                select (Digest: verified, ByteCount: hashing.Position)),
            (path, hashed) => publish((path, hashed.Digest, hashed.ByteCount))));

    private IO<SidecarEntry> Placed((FilePath Path, ContentDigest Digest, long ByteCount) staged, FilePath target, IO<Option<(FilePath Path, SidecarEntry Entry)>> current,
        Option<Precondition> when, Option<int> schemaVersion, BlobHeaders headers, Option<FileReceipt> seal = default,
        Func<SidecarEntry, IO<Unit>>? accepted = null, string? key = null, bool durable = false)
        => Locked(
            target.Folder,
            _address,
            from found in current
            let prior = found.Map(static held => held.Entry)
            from tested in IO.lift(Tested(when, prior, target))
            from written in IO.lift(() => File.GetLastWriteTimeUtc(staged.Path).Ticks)
            from fileId in FilePublication.Identity(staged.Path)
            from valid in IO.lift(Fault.Unless(seal.ForAll(receipt => fileId.IsSome && receipt.FileId == fileId), StorageReason.Corrupt, staged.Path))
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
                    durable || seal.IsSome ? _address.Durability : Flushing,
                    Some(previousSidecar.Match(
                        Some: kept => Record(meta, kept),
                        None: () => FilePublication.OffUi(Unrecorded(meta) | @catch(FilePublication.Missing, static _ => IO.pure(unit))))),
                    Some(Touched(target.Folder, receipt).Bind(_ => accepted?.Invoke(entry) ?? unitIO)),
                    receipt)
            from superseded in FilePublication.AfterClaim(found.Filter(held => held.Path != target)
                .Traverse(held => Deleted(held.Path).Bind(_ => FilePublication.Flushed(target.Folder, Flushing))).As(), receipt)
            select entry);

    private IO<WriteOutcome<FileReceipt>> Deduplicated(FilePath path, string key, (FilePath Path, ContentDigest Digest, long ByteCount) staged, Error error)
        => Pinned(path, pinned =>
                from size in IO.lift(Fault.Unless(pinned.Entry.ByteCount == staged.ByteCount, StorageReason.Corrupt, key))
                from actual in HashedStream(pinned.Stream, staged.Digest.Kind)
                from after in FilePublication.Identity(path)
                from stable in IO.lift(Fault.Unless(pinned.FileId.IsSome && pinned.FileId == after, StorageReason.PreconditionFailed, key))
                from outcome in IO.lift(Fault.Unless(actual.Digest == staged.Digest && actual.ByteCount == staged.ByteCount, StorageReason.Corrupt, key))
                select (WriteOutcome<FileReceipt>)new WriteOutcome<FileReceipt>.Deduplicated(pinned.Entry.Receipt(key) with { Digest = actual.Digest }))
            .Bind(found => IO.lift(found.ToFin(Fault.Of(StorageReason.PreconditionFailed, key, inner: error))));

    private IO<bool> Removed(FolderPath folder, IO<Option<(FilePath Path, SidecarEntry Entry)>> current, Option<Precondition> when) {
        return IO.lift(() => _address.Confined(folder)).Bind(_ => Locked(folder, _address,
            from found in current
            from tested in IO.lift(Tested(when, found.Map(static held => held.Entry), folder))
            from deleted in found.Traverse(Remove).As()
            select found.IsSome));

        IO<Unit> Remove((FilePath Path, SidecarEntry Entry) held)
            => Deleted(held.Path).Bind(_ => FilePublication.AfterClaim(Touched(folder, held.Path).Bind(_ => FilePublication.Flushed(folder, Flushing)), held.Path));
    }

    // --- [LOCKS]

    internal static IO<T> Locked<T>(FolderPath folder, FolderAddress address, IO<T> body)
        => Serialized(folder.To(),
            (from created in FilePublication.OffUi(IO.lift(() => Directory.CreateDirectory(folder)))
             from lockPath in IO.lift(FilePath.From(Path.Join(folder.To(), FolderAddress.Lock)))
             from value in StageLock.WaitAcquire(lockPath, unlinkOnDispose: address.Owner is FolderOwner.Caller).Using(_ => body, static (lease, result) => Released(IO.lift(lease.Dispose), result))
             select value).Ensuring(Vacated(address, folder)));

    internal static IO<Unit> Vacated(FolderAddress address, FolderPath folder)
        => address.Owner switch {
            FolderOwner.Store => unitIO,
            FolderOwner.Caller => FilePublication.OffUi(IO.lift(() => toSeq(SuperLinq.SuperEnumerable.Generate(folder.To(), static held => Path.GetDirectoryName(held) ?? held)
                        .TakeWhile(held => FolderPath.IsWithin(address.Staging, held))
                        .TakeWhile(static held => !Directory.EnumerateFileSystemEntries(held).Any()))
                    .Iter(static held => Directory.Delete(held)))
                | @catch(static error => error.HasException<IOException>() || error.HasException<UnauthorizedAccessException>(), static _ => unitIO)),
        };

    private static IO<T> Serialized<T>(string key, IO<T> body)
        => IO.lift(() => s_gates.Swap(held => held.AddOrUpdate(key, static lease => (lease.Gate, Users: lease.Users + 1),
                (Gate: new Lazy<SemaphoreSlim>(static () => new SemaphoreSlim(1, 1)), Users: 1)))[key].Gate.Value)
            .Using(
                gate => IO.liftAsync(env => gate.WaitAsync(env.Token).ToUnit())
                    .Using(_ => body, (_, result) => Released(IO.lift(() => ignore(gate.Release())), result)),
                (gate, result) => Released(Left(key, gate), result));

    private static IO<Unit> Released<T>(IO<Unit> release, Fin<T> result)
        => result switch {
            Fin<T>.Succ(StageManifest { State: StageState.Published } manifest) => FilePublication.AfterClaim(release, manifest),
            Fin<T>.Succ(SidecarEntry entry) => FilePublication.AfterClaim(release, entry),
            _ => release,
        };

    private static IO<Unit> Left(string key, SemaphoreSlim gate)
        => s_gates.SwapIO(held => held[key] switch {
            { Users: 1 } => held.Remove(key),
            var lease => held.SetItem(key, (lease.Gate, Users: lease.Users - 1)),
        }).Bind(remaining => when(!remaining.ContainsKey(key), IO.lift(gate.Dispose)).As());
}
