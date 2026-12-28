using System.Collections.Generic;
using System.ComponentModel;
using System.IO.Enumeration;
using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Storage.Documents;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class FolderInterpreter : StoreInterpreter {
    private readonly record struct BlobDestination(string Key, FolderPath Folder, Option<FilePath> Named, DigestKind Digest);

    private readonly FolderAddress _address;
    private readonly FolderEntries _entries;
    private readonly FolderListing _listing;
    private readonly FolderQueues _queues;
    private readonly IO<Instant> _shared;
    private readonly AtomHashMap<FilePath, StageLock> _stages;
    private readonly Option<Atom<(LanguageExt.HashSet<FolderPath> Folders, Seq<object> Receipts)>> _batch;

    internal FolderInterpreter(IO<Instant> now, FolderAddress address, AtomHashMap<FilePath, StageLock> stages, Option<Atom<(LanguageExt.HashSet<FolderPath> Folders, Seq<object> Receipts)>> batch)
        : base(now) {
        (_address, _stages, _batch) = (address, stages, batch);
        _entries = new FolderEntries(address, now, batch);
        _listing = new FolderListing(_entries);
        _shared = NativeFiles.Shared(address.Root) ? address.Clock : now;
        _queues = new FolderQueues(address, _shared);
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
            | StoreCapabilities.Watch;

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

    // --- [STAGES]

    internal override Fin<Execution<Seq<StagedSet>>> Stage(StageRequest request) => Staging.Answer(request, _shared);

    // --- [QUEUES]

    protected internal override Fin<Execution<WriteOutcome<Guid>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<Dedupe> dedupe) => _queues.Enqueue(queue, partition, data, priority, maxAttempts, delay, dedupe);

    protected internal override Fin<Execution<Seq<Lease<EncodedBytes, EncodedBytes>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count,
        Option<string> partition, Option<int> maxActive) => _queues.Lease(queue, worker, lease, count, partition, maxActive);

    protected internal override Fin<Execution<LeaseTransition>> ApplyLease(string queue, Guid id, DeliveryToken token, LeaseUpdate update)
        => _queues.Apply(queue, id, token, update);

    protected internal override Fin<Execution<bool>> Release(string queue, Guid id, ReleaseAction action) => _queues.Release(queue, id, action);

    protected internal override Fin<Execution<Seq<WorkItem<EncodedBytes, EncodedBytes>>>> Inspect(string queue, WorkFilter where) => _queues.Inspect(queue, where);

    protected internal override Fin<Execution<Seq<MaintenanceStep>>> Maintain(MaintenanceMode mode, Retention retention) => _queues.Maintain(mode, retention);

    // --- [NOTICES]

    protected internal override Fin<Execution<WatchSubscription>> OpenWatch(string channel, Option<string> prefix)
        => _address.ResolvedFolder(channel).Map(folder => Execution.Direct(WatchSubscription.FromSource(channel, prefix,
            from _ in NativeFiles.OffUi(NativeFiles.Answered(folder, IO.lift(() => _address.Confined(folder)).Bind(_ => IO.lift(() => Directory.CreateDirectory(folder)))))
            from watcher in use(() => new FileWatcher(folder, prefix))
            from started in IO.lift(watcher.Started)
            from looking in _address.Looks.Traverse(started.Looking).As()
            select new Source<ChangeNotice>(
                from notice in started.Notices.runSource
                from at in Now
                select new ChangeNotice(channel, notice.Key, notice.Kind, notice.Data, at)))));
}

internal sealed class FolderListing(FolderEntries entries) {
    private readonly record struct ListedFile(string Key, string Path, bool Directory);

    internal IO<long> Scan(Page page, Func<BlobMeta, IO<bool>> continueAfter, bool ordered)
        => InFolder(entries.Address.Root, 0L, page.Limit,
            () => BlobFiles(page, ordered).FoldWhileM(0L, (count, file) => ReadBlobMeta(file).Bind(found => found.Match(
                Some: row => continueAfter(row).Map(more => more && page.Limit.ForAll(max => count + 1 < max)
                    ? Next.Loop<long, long>(checked(count + 1))
                    : Next.Done<long, long>(checked(count + 1))),
                None: () => IO.pure(Next.Loop<long, long>(count))))));

    internal IO<Seq<BlobMeta>> Blobs(Page page)
        => InFolder(entries.Address.Root, Seq<BlobMeta>(), page.Limit, () => Collect(BlobFiles(page, ordered: true), page.Limit, ReadBlobMeta));

    internal IO<Seq<TResult>> Documents<TResult>(FolderPath folder, Page page,
        Func<string, CodecKind, FilePath, FileStream, SidecarEntry, IO<TResult>> selected)
        => InFolder(folder, Seq<TResult>(), page.Limit, () => Collect(
            Enumerated(folder, folder, new Page(), descendants: false)
                .SelectMany(file => FolderAddress.Document(file.Key).Map(heading => (File: file, heading.Key, heading.Kind, heading.Order)).ToSeq())
                .Where(row => Admitted(row.Key, page) && File.Exists(Path.ChangeExtension(row.File.Path, row.Kind.Key)))
                .GroupBy(static row => row.Key, StringComparer.Ordinal)
                .OrderBy(static rows => rows.Key, StringComparer.Ordinal),
            page.Limit,
            rows => rows.OrderBy(static row => row.Order)
                .FoldWhileM(Option<TResult>.None, (absent, row) => ReadListed(row.File.Path,
                        (path, stream, held) => selected(row.Key, row.Kind, path, stream, held))
                    .Map(found => found.IsSome
                        ? Next.Done<Option<TResult>, Option<TResult>>(found)
                        : Next.Loop<Option<TResult>, Option<TResult>>(absent)))));

    private IO<TResult> InFolder<TResult>(FolderPath folder, TResult empty, Option<int> limit, Func<IO<TResult>> work)
        => limit.Exists(static count => count <= 0)
            ? IO.pure(empty)
            : NativeFiles.OffUi(NativeFiles.Answered(folder, IO.lift(() => entries.Address.Confined(folder)).Bind(_ => work())));

    private static IO<Seq<TResult>> Collect<TSource, TResult>(IEnumerable<TSource> rows, Option<int> limit, Func<TSource, IO<Option<TResult>>> read)
        => rows.FoldWhileM(Seq<TResult>(), (values, row) => read(row).Map(found => found.Match(
            Some: value => limit.Exists(max => values.Count + 1 >= max)
                ? Next.Done<Seq<TResult>, Seq<TResult>>(values.Add(value))
                : Next.Loop<Seq<TResult>, Seq<TResult>>(values.Add(value)),
            None: () => Next.Loop<Seq<TResult>, Seq<TResult>>(values))));

    private IO<Option<BlobMeta>> ReadBlobMeta(ListedFile file)
        => ReadListed(file.Path, (_, _, held) => IO.pure(held.Describe(file.Key)));

    private IO<Option<TResult>> ReadListed<TResult>(string file, Func<FilePath, FileStream, SidecarEntry, IO<TResult>> read)
        => IO.lift(FilePath.From(file)).Bind(path =>
                entries.Pinned(path, held => read(path, held.Stream, held.Entry)))
            | @catch(NativeFiles.Missing, static _ => IO.pure(Option<TResult>.None));

    private IEnumerable<ListedFile> BlobFiles(Page page, bool ordered)
        => (ordered
                ? SuperEnumerable.TraverseDepthFirst(new ListedFile("", entries.Address.Root, Directory: true), node => node.Directory
                    ? Enumerated(entries.Address.Root, FolderPath.Of(node.Path), page, descendants: false, includeDirectories: true).OrderBy(static file => file.Key, StringComparer.Ordinal)
                    : [])
                : Enumerated(entries.Address.Root, entries.Address.Root, page, descendants: true))
            .Where(file => !file.Directory && Admitted(file.Key, page));

    private static bool Admitted(string key, Page page)
        => page.Prefix.ForAll(prefix => key.StartsWith(prefix, StringComparison.Ordinal))
            && page.After.ForAll(cursor => string.CompareOrdinal(key, cursor) > 0);

    private static IEnumerable<ListedFile> Enumerated(FolderPath root, FolderPath folder, Page page, bool descendants, bool includeDirectories = false) {
        using IEnumerator<ListedFile>? cursor = Open();
        while (cursor is not null && Advanced(cursor))
            yield return cursor.Current;

        IEnumerator<ListedFile>? Open() {
            try {
                return new FileSystemEnumerable<ListedFile>(
                    folder,
                    (ref entry) => {
                        string path = entry.ToFullPath();
                        return new ListedFile(Key(path, entry.IsDirectory), path, entry.IsDirectory);
                    },
                    new EnumerationOptions { RecurseSubdirectories = descendants, IgnoreInaccessible = false, AttributesToSkip = FileAttributes.None }) {
                    ShouldIncludePredicate = (ref entry) => entry.IsDirectory ? includeDirectories && Reached(ref entry) : !FolderAddress.Hidden(entry.FileName),
                    ShouldRecursePredicate = Reached,
                }.GetEnumerator();
            } catch (DirectoryNotFoundException) {
                return null;
            }
        }

        string Key(string path, bool directory) => Path.GetRelativePath(root, path).Replace(Path.DirectorySeparatorChar, '/') + (directory ? "/" : "");

        bool Reached(ref FileSystemEntry entry)
            => !FolderAddress.Hidden(entry.FileName) && !entry.Attributes.HasFlag(FileAttributes.ReparsePoint)
                && Key(entry.ToFullPath(), directory: true) is var reach
                && page.Prefix.ForAll(prefix => prefix.StartsWith(reach, StringComparison.Ordinal) || reach.StartsWith(prefix, StringComparison.Ordinal))
                && page.After.ForAll(cursor => cursor.StartsWith(reach, StringComparison.Ordinal) || string.CompareOrdinal(reach, cursor) > 0);

        static bool Advanced(IEnumerator<ListedFile> listed) {
            try {
                return listed.MoveNext();
            } catch (DirectoryNotFoundException) {
                return false;
            }
        }
    }
}

internal sealed class FileWatcher(FolderPath folder, Option<string> prefix) : IDisposable {
    private readonly NoticeBuffer<(string Key, ChangeKind Kind, Option<string> Data)> _buffer
        = new(256, static _ => ("", ChangeKind.Invalidated, None));

    private readonly FileSystemWatcher _watcher = new(folder) {
        IncludeSubdirectories = true,
        NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size,
    };

    internal Source<(string Key, ChangeKind Kind, Option<string> Data)> Notices => _buffer.Notices;

    internal FileWatcher Started() {
        _watcher.Created += (_, change) => ignore(Directory.Exists(change.FullPath)
            ? Posted(Key(change.FullPath), ChangeKind.Invalidated, None)
            : Posted(Scoped(Key(change.FullPath)), ChangeKind.Upserted, None));
        _watcher.Changed += (_, change) => Posted(Scoped(Key(change.FullPath)).Filter(_ => !Directory.Exists(change.FullPath)), ChangeKind.Upserted, None);
        _watcher.Deleted += (_, change) => Removed(Key(change.FullPath));
        _watcher.Renamed += (_, change) => ignore((Key(change.FullPath), Key(change.OldFullPath)) switch {
            (var key, var old) when Directory.Exists(change.FullPath) => Posted(key || old, ChangeKind.Invalidated, key.Bind(_ => old)),
            (var key, var old) => (Scoped(key), Scoped(old)) switch {
                ( { IsSome: true } next, { IsSome: true } prior) => Posted(next, ChangeKind.Renamed, prior),
                ( { IsSome: true } next, _) => Posted(next, ChangeKind.Upserted, None),
                _ => Removed(old),
            },
        });
        _watcher.Error += (_, failure) => ignore(failure.GetException() switch {
            InternalBufferOverflowException => _buffer.Publish(("", ChangeKind.Invalidated, None), replace: true),
            var thrown => _buffer.Complete(thrown),
        });
        _watcher.EnableRaisingEvents = true;
        return this;
    }

    [Description("Lists the folder again and again, and reports what another machine changed since the last look")]
    internal IO<ForkIO<Unit>> Looking(NodaTime.Duration interval)
        => Listed.Bind(first => use(Monad.recur(first, prior =>
                from waited in IO.yieldFor(interval.ToTimeSpan())
                from current in Listed | @catch(static error => error.HasException<IOException>(), _ => IO.pure(prior))
                select Next.Loop<HashMap<string, (DateTime Written, long Length)>, Unit>(Compared(prior, current))).As().Fork(),
            static looking => looking.Cancel));

    private IO<HashMap<string, (DateTime Written, long Length)>> Listed
        => NativeFiles.OffUi(IO.lift(() => toHashMap(new DirectoryInfo(folder.To()).EnumerateFiles("*", SearchOption.AllDirectories)
            .Where(file => Scoped(Key(file.FullName)).IsSome)
            .Select(static file => (file.FullName, (Written: file.LastWriteTimeUtc, file.Length))))));

    private HashMap<string, (DateTime Written, long Length)> Compared(HashMap<string, (DateTime Written, long Length)> prior, HashMap<string, (DateTime Written, long Length)> current) {
        _ = current.Filter((path, stamp) => prior.Find(path) != Some(stamp)).Keys.Iter(path => Posted(Key(path), ChangeKind.Upserted, None));
        _ = prior.Filter((path, _) => !current.ContainsKey(path)).Keys.Iter(path => Posted(Key(path), ChangeKind.Deleted, None));
        return current;
    }

    private Option<string> Key(string path)
        => Some(Path.GetRelativePath(folder, path).Replace(Path.DirectorySeparatorChar, '/'))
            .Filter(static relative => !FolderAddress.Concealed(relative))
            .Map(static relative => FolderAddress.Document(relative).Map(static document => document.Key).IfNone(relative));

    private Option<string> Scoped(Option<string> key) => key.Filter(name => prefix.ForAll(stated => name.StartsWith(stated, StringComparison.Ordinal)));

    private Unit Removed(Option<string> key)
        => key.Exists(name => prefix.Exists(stated => stated.StartsWith(name + '/', StringComparison.Ordinal)))
            ? Posted(key, ChangeKind.Invalidated, None)
            : Posted(Scoped(key), ChangeKind.Deleted, None);

    private Unit Posted(Option<string> key, ChangeKind kind, Option<string> data) => key.Iter(held => ignore(_buffer.Publish((held, kind, data))));

    public void Dispose() {
        using NoticeBuffer<(string Key, ChangeKind Kind, Option<string> Data)> owned = _buffer;
        _watcher.Dispose();
    }
}
