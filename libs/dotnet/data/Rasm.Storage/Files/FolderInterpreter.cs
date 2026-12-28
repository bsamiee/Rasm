using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Storage.Documents;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class FolderInterpreter : StoreInterpreter {
    private readonly record struct BlobDestination(string Key, FolderPath Folder, Option<FilePath> Named, DigestKind Digest);

    private readonly FolderAddress _address;
    private readonly FolderEntries _entries;
    private readonly FolderListing _listing;
    private readonly FolderQueues _queues;
    private readonly AtomHashMap<FilePath, StageLock> _stages;
    private readonly Option<Atom<(HashSet<FolderPath> Folders, Seq<object> Receipts)>> _batch;

    internal FolderInterpreter(IO<Instant> now, FolderAddress address, AtomHashMap<FilePath, StageLock> stages, Option<Atom<(HashSet<FolderPath> Folders, Seq<object> Receipts)>> batch)
        : base(now) {
        (_address, _stages, _batch) = (address, stages, batch);
        _entries = new FolderEntries(address, now, batch);
        _listing = new FolderListing(_entries);
        _queues = new FolderQueues(address, now);
        Staging = new FolderStaging(_entries, stages);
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
                .Ensuring(touched.ValueIO.Bind(held => _address.Durability.Flush(toSeq(held.Folders))
                    .MapFail(error => StorageFailure.After(held.Receipts, error)))));

    // --- [DOCUMENTS]

    protected internal override Fin<Execution<Option<Stored<EncodedBytes>>>> GetDocument(string collection, string key)
        => _address.Documents(collection, key).Map(rows => Execution.Direct(NativeFiles.Answered(key,
            rows.FoldM(
                Option<Stored<EncodedBytes>>.None,
                (found, row) => found.IsSome
                    ? IO.pure(found)
                    : _entries.Pinned(row.Path, held => ReadDocument(key, row.Kind, row.Path, held.Stream, held.Entry)))
            | @catch(NativeFiles.Missing, static _ => IO.pure(Option<Stored<EncodedBytes>>.None)))));

    protected internal override Fin<Execution<Revision>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => from rows in _address.Documents(collection, key)
           let target = rows.First(row => row.Kind == content.Kind).Path
           let current = _entries.Probed(rows.Map(static row => row.Path))
           select Execution.Direct(NativeFiles.Answered(target, _entries.Digested(
                       target.Folder,
                       DigestKind.Xxh128,
                       BlobSource.Writing(content.Bytes),
                       staged => _entries.Placed(staged, target, current, when, version, new BlobHeaders())))
                   .Map(static entry => entry.Revision),
               revision => (Key: key, Revision: revision));

    protected internal override Fin<Execution<bool>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => _address.Documents(collection, key).Map(rows => Execution.Direct(
            NativeFiles.Answered(key, _entries.Removed(rows[0].Path.Folder, _entries.Probed(rows.Map(static row => row.Path)), when)), _ => (collection, key)));

    protected internal override Fin<Execution<Seq<Stored<Unit>>>> ListDocuments(string collection, Page page)
        => _address.ResolvedFolder(collection).Map(folder => Execution.Direct(_listing.Documents(folder, page, static (key, _, _, _, held) => IO.pure(held.Describe(key, unit)))));

    protected internal override Fin<Execution<Seq<Stored<EncodedBytes>>>> ListDocumentValues(string collection, Page page)
        => _address.ResolvedFolder(collection).Map(folder => Execution.Direct(_listing.Documents(folder, page, ReadDocument)));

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
        => _address.ResolvedFile(key).Map(path => Execution.Direct(NativeFiles.Answered(key, _entries.Entry(path).Map(found => found.Map(held => held.Describe(key))))));

    protected internal override Fin<Execution<Option<(BlobMeta Meta, Stream Content)>>> ReadBlob(string key, BlobRead read, Option<Revision> revision = default)
        => _address.ResolvedFile(key).Map(path => Execution.Direct(NativeFiles.Answered(key, _entries.OpenPinned(path)
            .Transferring(found => found.Traverse(held => OpenStream(key, read, revision, held.Stream, held.Entry)).As(), FolderEntries.ReleasePinned)
            | @catch(NativeFiles.Missing, static _ => IO.pure(Option<(BlobMeta Meta, Stream Content)>.None)))));

    internal Fin<Execution<bool>> ConfirmBlob(FileReceipt receipt)
        => _address.ResolvedFile(receipt.Key).Map(path => Execution.Direct(NativeFiles.Answered(receipt.Key,
            IO.lift(() => _address.Confined(path)).Bind(_ => use(path.OpenRead)
                .Bind(content => RandomAccess.GetLength(content.SafeFileHandle) == receipt.ByteCount ? receipt.VerifyBytes(content) : IO.pure(value: false))
                .Bracket())
            | @catch(NativeFiles.Missing, static _ => IO.pure(value: false)))));

    private static IO<(BlobMeta Meta, Stream Content)> OpenStream(string key, BlobRead read, Option<Revision> revision, FileStream content, SidecarEntry held)
        => from matched in IO.lift(Fault.Unless(revision.ForAll(expected => expected == held.Revision), StorageReason.Conflict, (Key: key, Expected: revision, held.Revision)))
           from current in revision.IsNone ? unitIO : FolderEntries.HashedStream(content, held.Digest.Kind)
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
            BlobSource.Stored stored => _address.ResolvedFile(stored.Key).Map(path => _entries.ReadCopy(path, stored.Key, (encode, inherited) => Write(encode, headers.Over(inherited)))),
            BlobSource.Bytes or BlobSource.Writer or BlobSource.File or BlobSource.Input or BlobSource.PathWriter => source.Encoder.Map(encode => Write(encode, headers)),
        };

        IO<WriteOutcome<FileReceipt>> Write(Func<Stream, IO<Unit>> encode, BlobHeaders effective)
            => NativeFiles.Answered(destination.Folder, _entries.Digested(destination.Folder, destination.Digest, encode, staged =>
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
            => _entries.Placed(staged, path, _entries.Probed(Seq(path)), condition, None, effective, key: key)
                .Map<WriteOutcome<FileReceipt>>(entry => new WriteOutcome<FileReceipt>.Created(entry.Receipt(key)));
    }

    private IO<WriteOutcome<FileReceipt>> Deduplicated(FilePath path, string key, (FilePath Path, ContentDigest Digest, long ByteCount) staged, Error error)
        => _entries.Pinned(path, pinned =>
                from size in IO.lift(Fault.Unless(pinned.Entry.ByteCount == staged.ByteCount, StorageReason.Corrupt, key))
                from actual in FolderEntries.HashedStream(pinned.Stream, staged.Digest.Kind)
                from after in FilePublication.Identity(path)
                from stable in IO.lift(Fault.Unless(pinned.FileId.IsSome && pinned.FileId == after, StorageReason.PreconditionFailed, key))
                from outcome in IO.lift(Fault.Unless(actual.Digest == staged.Digest && actual.ByteCount == staged.ByteCount, StorageReason.Corrupt, key))
                select (WriteOutcome<FileReceipt>)new WriteOutcome<FileReceipt>.Deduplicated(pinned.Entry.Receipt(key) with { Digest = actual.Digest }))
            .Bind(found => IO.lift(found.ToFin(Fault.Of(StorageReason.PreconditionFailed, key, inner: error))));

    protected internal override Fin<Execution<bool>> DeleteBlob(string key, Option<Precondition> when)
        => _address.ResolvedFile(key).Map(path => Execution.Direct(
            NativeFiles.Answered(key, _entries.Removed(path.Folder, _entries.Probed(Seq(path)), when)), _ => key));

    protected internal override Fin<Execution<Seq<BlobMeta>>> ListBlobs(Page page) => Execution.Direct(_listing.Blobs(page));

    protected internal override Fin<Execution<long>> ScanBlobs(Page page, Func<BlobMeta, IO<bool>> continueAfter)
        => page.Validated().Map(valid => Execution.Direct(_listing.Scan(valid, continueAfter, ordered: true)));

    internal Fin<Execution<long>> ScanBlobsUnordered(Option<string> prefix, Func<BlobMeta, IO<bool>> continueAfter, Option<int> limit)
        => Fault.Unless(limit.ForAll(static count => count >= 0), StorageReason.Invalid, limit)
            .Map(_ => Execution.Direct(_listing.Scan(new Page(Prefix: prefix, Limit: limit), continueAfter, ordered: false)));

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

    // --- [NOTICES]

    protected internal override Fin<Execution<WatchSubscription>> OpenWatch(string channel, Option<string> prefix)
        => _address.ResolvedFolder(channel).Map(folder => Execution.Direct(WatchSubscription.FromSource(channel, prefix,
            from _ in NativeFiles.OffUi(NativeFiles.Answered(folder, IO.lift(() => _address.Confined(folder)).Bind(_ => IO.lift(() => Directory.CreateDirectory(folder)))))
            from watcher in use(() => new FileWatcher(folder, prefix))
            from started in IO.lift(watcher.Started)
            select new Source<ChangeNotice>(
                from notice in started.Notices.runSource
                from at in Now
                select new ChangeNotice(channel, notice.Key, notice.Kind, notice.Data, at)))));
}
