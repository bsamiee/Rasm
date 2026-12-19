using System.Collections.Generic;
using System.IO.Enumeration;
using System.Text.Json.Serialization.Metadata;
using System.Threading.Channels;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Data.Files;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SidecarEntry(Revision Revision, Option<int> SchemaVersion, Instant UpdatedAt, long ByteCount, long Written, ContentDigest Digest, BlobHeaders Headers) {
    public Option<(ulong VolumeId, ulong FileId)> FileId { get; init; }

    internal BlobMeta Describe(string key) => new(key, ByteCount, Some(Digest), Revision, UpdatedAt, Headers);

    internal Stored<T> Describe<T>(string key, T value) => new(key, value, Revision, UpdatedAt, ByteCount, SchemaVersion);
}

internal sealed record Sidecar(SidecarEntry Current, Option<SidecarEntry> Prior) {
    internal static StoreCodec<Sidecar> Codec { get; } = StoreCodec.Json<Sidecar>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));

    internal IO<Option<SidecarEntry>> Match(FileStream stream, long bytes, long written, Option<(ulong VolumeId, ulong FileId)> actualId) {
        Seq<SidecarEntry> matches = Current.Cons(Prior.ToSeq()).Filter(entry => entry.ByteCount == bytes && entry.Written == written);
        return matches.IsEmpty
            ? IO.pure(Option<SidecarEntry>.None)
            : matches.Find(entry => actualId.IsSome && entry.FileId == actualId)
                .Match(
                    Some: static entry => IO.pure(Some(entry)),
                    None: () => matches.Map(static entry => entry.Digest.Kind).Distinct().FoldM(
                        Option<SidecarEntry>.None,
                        (found, kind) => found.IsSome
                            ? IO.pure(found)
                            : FolderInterpreter.HashedStream(stream, kind)
                                .Map(hash => matches.Find(entry => entry.ByteCount == hash.ByteCount && entry.Digest == hash.Digest))));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class FolderInterpreter : StoreInterpreter {
    private static readonly Atom<HashMap<string, (Lazy<SemaphoreSlim> Gate, int Users)>> s_gates = Atom(HashMap<string, (Lazy<SemaphoreSlim> Gate, int Users)>());
    private static readonly IComparer<string> s_reverseOrdinal = Comparer<string>.Create(static (left, right) => string.CompareOrdinal(right, left));

    private readonly FolderAddress _address;
    private readonly AtomHashMap<FilePath, StageLock> _stages;
    private readonly Option<Atom<LanguageExt.HashSet<FolderPath>>> _batch;

    internal FolderInterpreter(IO<Instant> now, FolderAddress address, AtomHashMap<FilePath, StageLock> stages, Option<Atom<LanguageExt.HashSet<FolderPath>>> batch)
        : base(now) {
        (_address, _stages, _batch) = (address, stages, batch);
        Staging = new FolderStaging(this);
    }

    protected internal override StageBackend Staging { get; }

    // --- [LIFECYCLE]

    protected internal override StoreCapabilities Capabilities
        => StoreCapabilities.Batch
            | StoreCapabilities.BatchMatching
            | StoreCapabilities.BatchStreams
            | StoreCapabilities.Documents
            | StoreCapabilities.DeleteDocument
            | StoreCapabilities.Blobs
            | StoreCapabilities.Stages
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

    protected internal override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => Batched(scoped => IO.lift(() => plan(scoped)).Bind(static stage => stage)).Bind(static read => read);

    // --- [DOCUMENTS]

    protected internal override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => _address.Documents(collection, key).Map(rows => FilePublication.Answered(key,
                rows.FoldM(
                    Option<Stored<EncodedBytes>>.None,
                    (found, row) => found.IsSome
                        ? IO.pure(found)
                        : OpenPinned(row.Path)
                            .Bind(opened => opened.Traverse(held => ReadDocument(key, row.Kind, row.Path, held.Stream, held.Entry)).As())
                            .Bracket())
                | @catch(FilePublication.Missing, static _ => IO.pure(Option<Stored<EncodedBytes>>.None)))
            .Map(IO.pure));

    protected internal override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => from rows in _address.Documents(collection, key)
           let target = rows.First(row => row.Kind == content.Kind).Path
           let current = Probed(rows.Map(static row => row.Path), identity)
           select FilePublication.Answered(target, Digested(
                   target.Folder,
                   DigestKind.Xxh128,
                   FilePublication.Writing(content.Bytes),
                   staged => Placed(staged, target, current, when, version, new BlobHeaders())))
               .Map(static entry => entry.Revision)
               .Map(IO.pure);

    protected internal override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => _address.Documents(collection, key).Map(rows => FilePublication.Answered(
            key, Removed(rows[0].Path.Folder, Probed(rows.Map(static row => row.Path), identity), when)).Map(IO.pure));

    protected internal override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page)
        => _address.ResolvedFolder(collection).Map(folder => FilePublication.Answered(collection, Listed(
                folder,
                SearchOption.TopDirectoryOnly,
                FolderAddress.Document,
                page,
                static (stored, _, _, _, held) => IO.pure(held.Describe(stored, unit))))
            .Map(IO.pure));

    protected internal override Fin<IO<IO<Seq<Stored<EncodedBytes>>>>> ListDocumentValues(string collection, Page page)
        => _address.ResolvedFolder(collection).Map(folder => FilePublication.Answered(collection, Listed(
                folder,
                SearchOption.TopDirectoryOnly,
                FolderAddress.Document,
                page,
                ReadDocument))
            .Map(IO.pure));

    private static IO<Stored<EncodedBytes>> ReadDocument(string key, CodecKind kind, FilePath path, FileStream content, SidecarEntry entry)
        => from reset in IO.lift(() => content.Position = 0)
           from bytes in IO.lift(() => new byte[entry.ByteCount])
           from filled in IO.liftVAsync(env => content.ReadExactlyAsync(bytes, env.Token).ToUnit())
           from same in guard<Error>(
               RandomAccess.GetLength(content.SafeFileHandle) == entry.ByteCount && ContentDigest.Compute(entry.Digest.Kind, bytes) == entry.Digest,
               () => Fault.Of(DataReason.Contended, (Path: path, entry.Revision)))
           select entry.Describe(key, new EncodedBytes(kind, bytes));

    // --- [BLOBS]

    protected internal override Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key)
        => _address.ResolvedFile(key).Map(path => FilePublication.Answered(key, Entry(path).Map(found => found.Map(held => held.Describe(key)))).Map(IO.pure));

    protected internal override Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read)
        => _address.ResolvedFile(key).Map(path => FilePublication.Answered(key, OpenPinned(path)
                .Bind(found => found.Traverse(held => OpenStream(key, read, held.Stream, held.Entry)).As())
                | @catch(FilePublication.Missing, static _ => IO.pure(Option<(BlobMeta Meta, Stream Content)>.None)))
            .Map(IO.pure));

    internal Fin<IO<IO<bool>>> ConfirmBlob(FileReceipt receipt)
        => _address.ResolvedFile(receipt.Key).Map(path => FilePublication.Answered(receipt.Key,
                IO.lift(() => _address.Confined(path)).Bind(_ => use(() => path.OpenRead())
                    .Bind(content => RandomAccess.GetLength(content.SafeFileHandle) != receipt.ByteCount
                        ? IO.pure(value: false)
                        : receipt.VerifyBytes(content))
                    .Bracket())
                | @catch(FilePublication.Missing, static _ => IO.pure(value: false)))
            .Map(IO.pure));

    private static IO<(BlobMeta Meta, Stream Content)> OpenStream(string key, BlobRead read, FileStream content, SidecarEntry held)
        => (from offset in IO.lift(Fin<long> () => read switch {
                BlobRead.Range { Offset: var start } when start >= held.ByteCount => Fault.Of(DataReason.RangeNotSatisfiable, (Key: key, Offset: start, held.ByteCount)),
                BlobRead.Range { Offset: var start } => start,
                BlobRead.Full or BlobRead.Verified => 0L,
            })
            from positioned in IO.lift(() => content.Position = offset)
            select (Meta: held.Describe(key), Content: read switch {
                BlobRead.Verified => (Stream)new DigestStream(
                    content,
                    held.Digest.Kind,
                    limit: held.ByteCount < long.MaxValue ? Some(held.ByteCount + 1) : None,
                    expected: held.Digest,
                    expectedLength: held.ByteCount),
                BlobRead.Range { Length: var length } => length.Fold<Stream>(content, static (opened, count) => new BlobStream(opened, count)),
                BlobRead.Full => content,
            }))
            .IfFail(error => IO.liftVAsync(() => content.DisposeAsync().ToUnit()).Uninterrupted
                .MapFail(cleanup => error + cleanup)
                .Bind(_ => IO.fail<(BlobMeta Meta, Stream Content)>(error)));

    protected internal override Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => from destination in target switch {
            BlobTarget.Named { Key: var key } => _address.ResolvedFile(key)
                .Map(path => (path.Folder, Kind: DigestKind.Xxh128, Target: Left<(string Key, FilePath Path), (string Prefix, FolderPath Folder)>((key, path)))),
            BlobTarget.ContentAddressed { Prefix: var prefix, Digest: var kind } => _address.ResolvedFolder(prefix)
                .Map(folder => (Folder: folder, Kind: kind, Target: Right<(string Key, FilePath Path), (string Prefix, FolderPath Folder)>((prefix, folder)))),
        }
           from execution in PlanWrite(destination, source, headers, when)
           select execution.Map(IO.pure);

    private Fin<IO<WriteOutcome<FileReceipt>>> PlanWrite(
        (FolderPath Folder, DigestKind Kind, Either<(string Key, FilePath Path), (string Prefix, FolderPath Folder)> Target) destination,
        BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => source switch {
            BlobSource.Bytes { Data: var data } => WriteWith(destination, FilePublication.Writing(data), headers, when),
            BlobSource.Writer { Encode: var encode } => WriteWith(destination, encode, headers, when),
            BlobSource.File { Path: var path } => WriteWith(destination, Copied(path.Opened()), headers, when),
            BlobSource.Stored { Key: var key } => _address.ResolvedFile(key).Map(path => FilePublication.Answered(destination.Folder,
                OpenPinned(path)
                    .Bind(opened => IO.lift(opened.ToFin(Fault.Of(DataReason.NotFound, key)))
                        .Bind(pinned => Digested(
                            destination.Folder,
                            destination.Kind,
                            CopiedVerified(pinned.Stream, pinned.Entry),
                            staged => StoreBlob(destination.Target, staged, when, headers.Over(pinned.Entry.Headers)))))
                    .Bracket())),
        };

    private IO<WriteOutcome<FileReceipt>> WriteWith(
        (FolderPath Folder, DigestKind Kind, Either<(string Key, FilePath Path), (string Prefix, FolderPath Folder)> Target) destination,
        Func<Stream, IO<Unit>> encode, BlobHeaders headers, Option<Precondition> when)
        => FilePublication.Answered(destination.Folder,
            Digested(destination.Folder, destination.Kind, encode, staged => StoreBlob(destination.Target, staged, when, headers)));

    private IO<WriteOutcome<FileReceipt>> StoreBlob(Either<(string Key, FilePath Path), (string Prefix, FolderPath Folder)> target,
        (FilePath Path, ContentDigest Digest, long ByteCount) staged, Option<Precondition> when, BlobHeaders headers)
        => target.Match(
            Left: named => PublishBlob(named.Key, named.Path, staged, when, headers),
            Right: addressed => {
                string hex = staged.Digest.Hex;
                string key = $"{addressed.Prefix}/{hex}";
                return IO.lift(FilePath.From(Path.Join(addressed.Folder.To(), hex)))
                    .Bind(path => PublishBlob(key, path, staged, Some<Precondition>(new Precondition.Absent()), headers)
                        | @catch(DataReason.Taken.IsCauseOf, error => Deduplicated(path, key, staged, error)));
            });

    private IO<WriteOutcome<FileReceipt>> PublishBlob(string key, FilePath path, (FilePath Path, ContentDigest Digest, long ByteCount) staged,
        Option<Precondition> when, BlobHeaders headers)
        => Placed(staged, path, Probed(Seq(path), identity), when, None, headers)
            .Map<WriteOutcome<FileReceipt>>(entry => new WriteOutcome<FileReceipt>.Created(new FileReceipt(key, staged.ByteCount, staged.Digest, entry.FileId, entry.Revision)));

    protected internal override Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when)
        => _address.ResolvedFile(key).Map(path => FilePublication.Answered(key, Removed(path.Folder, Probed(Seq(path), identity), when)).Map(IO.pure));

    protected internal override Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Page page)
        => FilePublication.Answered(_address.Root, Listed(
            _address.Root, SearchOption.AllDirectories, static name => Some((Key: name, Part: unit)), page, static (key, _, _, _, entry) => IO.pure(entry.Describe(key)))).Map(IO.pure);

    internal Fin<IO<IO<long>>> ScanBlobs(Page page, Func<BlobMeta, IO<bool>> visit, int batchSize)
        => (page.Validated(), Fault.Unless(batchSize > 0, DataReason.Invalid, batchSize))
            .Apply((valid, _) => FilePublication.Answered(_address.Root,
                IO.lift(() => _address.Confined(_address.Root))
                    .Bind(_ => valid.Limit.Exists(static count => count is 0)
                        ? IO.pure(0L)
                        : +Monad.recur((Cursor: valid.After, Visited: 0L), state => {
                            int take = valid.Limit.Map(max => (int)long.Min(batchSize, max - state.Visited)).IfNone(batchSize);
                            return take <= 0
                                ? IO.pure(Next.Done<(Option<string> Cursor, long Visited), long>(state.Visited))
                                : Listed(
                                        _address.Root,
                                        SearchOption.AllDirectories,
                                        static name => Some((Key: name, Part: unit)),
                                        new Page(valid.Prefix, state.Cursor, Some(take)),
                                        static (key, _, _, _, entry) => IO.pure(entry.Describe(key)))
                                    .Bind(batch => batch.IsEmpty
                                        ? IO.pure(Next.Done<(Option<string> Cursor, long Visited), long>(state.Visited))
                                        : VisitBatch(batch, visit, state.Visited)
                                            .Map(step => !step.Keep || batch.Count < take || valid.Limit.Exists(max => step.Visited >= max)
                                                ? Next.Done<(Option<string> Cursor, long Visited), long>(step.Visited)
                                                : Next.Loop<(Option<string> Cursor, long Visited), long>((Some(batch[^1].Key), step.Visited))));
                        }))).Map(IO.pure))
            .As();

    internal Fin<IO<IO<long>>> ScanBlobsUnordered(Option<string> prefix, Func<BlobMeta, IO<bool>> visit, Option<int> limit)
        => Fault.Unless(limit.ForAll(static count => count >= 0), DataReason.Invalid, limit)
            .Map(_ => FilePublication.Answered(_address.Root,
                IO.lift(() => _address.Confined(_address.Root))
                    .Bind(_ => limit.Exists(static count => count is 0)
                        ? IO.pure(0L)
                        : IO.liftVAsync(async env => {
                            long visited = 0;
                            try {
                                foreach (string file in EnumerateFiles(_address.Root, SearchOption.AllDirectories, prefix, None)) {
                                    env.Token.ThrowIfCancellationRequested();
                                    string key = Path.GetRelativePath(_address.Root, file).Replace(Path.DirectorySeparatorChar, '/');
                                    if (!prefix.ForAll(stated => key.StartsWith(stated, StringComparison.Ordinal)))
                                        continue;

                                    Option<BlobMeta> found = await ReadListedItem(
                                            (Key: key, Part: unit, File: file),
                                            static (stored, _, _, _, entry) => IO.pure(entry.Describe(stored)))
                                        .RunAsync(env).ConfigureAwait(false);
                                    if (found.ValueUnsafe() is not { } meta)
                                        continue;

                                    bool keep = await visit(meta).RunAsync(env).ConfigureAwait(false);
                                    visited = checked(visited + 1);
                                    if (!keep || limit.Exists(max => visited >= max))
                                        break;
                                }
                            } catch (DirectoryNotFoundException) {
                                return visited;
                            }

                            return visited;
                        }))).Map(IO.pure));

    private static IO<(long Visited, bool Keep)> VisitBatch(Seq<BlobMeta> batch, Func<BlobMeta, IO<bool>> visit, long initial)
        => batch.FoldWhileM(
            (Visited: initial, Keep: true),
            (acc, meta) => visit(meta).Map(keep => {
                long next = checked(acc.Visited + 1);
                return keep
                    ? Next.Loop<(long Visited, bool Keep), (long Visited, bool Keep)>((next, true))
                    : Next.Done<(long Visited, bool Keep), (long Visited, bool Keep)>((next, false));
            }));

    // --- [NOTICES]

    protected internal override Fin<IO<IO<WatchSubscription>>> OpenWatch(string channel, Option<string> prefix)
        => _address.ResolvedFolder(channel).Map(folder => WatchSubscription.FromSource(channel, prefix,
            from _ in FilePublication.OffUi(FilePublication.Answered(folder, IO.lift(() => _address.Confined(folder)).Bind(_ => IO.lift(() => Directory.CreateDirectory(folder)))))
            from watcher in use(() => new FileWatcher(folder, prefix))
            from started in IO.lift(watcher.Started)
            select new Source<ChangeNotice>(
                from notice in started.Notices.runSource
                from at in Now
                select new ChangeNotice(channel, notice.Key, notice.Kind, notice.Data, at))).Map(IO.pure));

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

    private IO<Option<(FileStream Stream, SidecarEntry Entry, Option<(ulong VolumeId, ulong FileId)> FileId)>> OpenPinned(FilePath path)
        => (from confined in IO.lift(() => _address.Confined(path))
            from opened in (
                from stream in use(() => path.OpenRead())
                let bytes = RandomAccess.GetLength(stream.SafeFileHandle)
                let at = File.GetLastWriteTimeUtc(stream.SafeFileHandle)
                from fileId in FilePublication.Identity(stream.SafeFileHandle, path)
                from entry in Metadata(path, stream, bytes, at, fileId)
                select (Stream: stream, Entry: entry, FileId: fileId)).BracketFail()
            select Some(opened))
            | @catch(FilePublication.Missing, static _ => IO.pure(Option<(FileStream Stream, SidecarEntry Entry, Option<(ulong VolumeId, ulong FileId)> FileId)>.None));

    private IO<Option<SidecarEntry>> Entry(FilePath path)
        => OpenPinned(path).Map(static opened => opened.Map(static held => held.Entry)).Bracket();

    private IO<SidecarEntry> Metadata(FilePath path, FileStream stream, long bytes, DateTime at, Option<(ulong VolumeId, ulong FileId)> fileId)
        => from meta in IO.lift(Beside(path, FolderAddress.Meta))
           from confined in IO.lift(() => _address.Confined(meta))
           from found in FilePublication.Read(meta, Sidecar.Codec)
           from matched in found.Match(Some: sidecar => sidecar.Match(stream, bytes, at.Ticks, fileId), None: static () => IO.pure(Option<SidecarEntry>.None))
           from entry in matched.Map(static held => IO.pure(held)).IfNone(() => HashedStream(stream, DigestKind.Xxh128).Map(hashed =>
               new SidecarEntry(Revision.Of(hashed.Digest), None, at.ToInstant(), hashed.ByteCount, at.Ticks, hashed.Digest, new BlobHeaders()) { FileId = fileId }))
           select entry;

    private IO<Option<(T Row, SidecarEntry Entry)>> Probed<T>(Seq<T> rows, Func<T, FilePath> path)
        => rows.FoldM(
            Option<(T Row, SidecarEntry Entry)>.None,
            (found, row) => iff(found.IsSome, IO.pure(found), Entry(path(row)).Map(entry => entry.Map(held => (Row: row, Entry: held)))).As());

    private static FileSystemEnumerable<string> EnumerateFiles(FolderPath folder, SearchOption depth, Option<string> prefix, Option<string> after)
        => new(
            folder,
            static (ref entry) => entry.ToFullPath(),
            new EnumerationOptions {
                RecurseSubdirectories = depth is SearchOption.AllDirectories,
                IgnoreInaccessible = false,
                AttributesToSkip = FileAttributes.None,
            }) {
            ShouldIncludePredicate = static (ref entry) => !entry.IsDirectory && !FolderAddress.Hidden(entry.FileName),
            ShouldRecursePredicate = (ref entry) => !FolderAddress.Hidden(entry.FileName)
                && !entry.Attributes.HasFlag(FileAttributes.ReparsePoint)
                && Path.GetRelativePath(folder, entry.ToFullPath()).Replace(Path.DirectorySeparatorChar, '/') + '/' is var reach
                && prefix.ForAll(stated => stated.StartsWith(reach, StringComparison.Ordinal) || reach.StartsWith(stated, StringComparison.Ordinal))
                && after.ForAll(cursor => cursor.StartsWith(reach, StringComparison.Ordinal) || string.CompareOrdinal(reach, cursor) > 0),
        };

    private IO<Seq<TItem>> Listed<TPart, TItem>(FolderPath folder, SearchOption depth, Func<string, Option<(string Key, TPart Part)>> keyed, Page page,
        Func<string, TPart, FilePath, FileStream, SidecarEntry, IO<TItem>> item)
        => IO.lift(() => _address.Confined(folder)).Bind(_ => page.Limit.Match(
            Some: limit => limit <= 0
                ? IO.pure(Seq<TItem>())
                : ListedBounded(folder, depth, keyed, page.Prefix, page.After, limit, item),
            None: () => FilePublication.OffUi(IO.lift(() => toSeq(EnumerateFiles(folder, depth, page.Prefix, page.After)).Strict())
                    | @catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(Seq<string>())))
                .Bind(files => page
                    .Ordered(
                        files.Choose(file => keyed(Path.GetRelativePath(folder, file).Replace(Path.DirectorySeparatorChar, '/'))
                            .Map(held => (held.Key, held.Part, File: file))),
                        static row => row.Key)
                    .ChooseM(row => ReadListedItem(row, item)))));

    private IO<Seq<TItem>> ListedBounded<TPart, TItem>(FolderPath folder, SearchOption depth, Func<string, Option<(string Key, TPart Part)>> keyed,
        Option<string> prefix, Option<string> after, int limit, Func<string, TPart, FilePath, FileStream, SidecarEntry, IO<TItem>> item)
        => +Monad.recur((Cursor: after, Collected: Seq<TItem>()), state => {
            int remaining = limit - state.Collected.Count;
            return remaining <= 0
                ? IO.pure(Next.Done<(Option<string> Cursor, Seq<TItem> Collected), Seq<TItem>>(state.Collected))
                : FilePublication.OffUi(IO.lift(() => SelectBoundedCandidates(folder, depth, keyed, prefix, state.Cursor, remaining))
                        | @catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure((Rows: Seq<(string Key, TPart Part, string File)>(), HasMore: false))))
                    .Bind(candidates => candidates.Rows.IsEmpty
                        ? IO.pure(Next.Done<(Option<string> Cursor, Seq<TItem> Collected), Seq<TItem>>(state.Collected))
                        : candidates.Rows.FoldM(state.Collected, (acc, row) => ReadListedItem(row, item).Map(found => found.Fold(acc, static (held, value) => held.Add(value))))
                            .Map(next => next.Count >= limit || !candidates.HasMore
                                ? Next.Done<(Option<string> Cursor, Seq<TItem> Collected), Seq<TItem>>(next)
                                : Next.Loop<(Option<string> Cursor, Seq<TItem> Collected), Seq<TItem>>((Some(candidates.Rows[^1].Key), next))));
        });

    private static (Seq<(string Key, TPart Part, string File)> Rows, bool HasMore) SelectBoundedCandidates<TPart>(FolderPath folder, SearchOption depth,
        Func<string, Option<(string Key, TPart Part)>> keyed, Option<string> prefix, Option<string> after, int limit) {
        PriorityQueue<(string Key, TPart Part, string File), string> heap = new(limit, s_reverseOrdinal);
        bool hasMore = false;
        foreach (string file in EnumerateFiles(folder, depth, prefix, after)) {
            Option<(string Key, TPart Part)> parsed = keyed(Path.GetRelativePath(folder, file).Replace(Path.DirectorySeparatorChar, '/'));
            if (parsed.ToNullable() is not (var key, var part))
                continue;

            if (!prefix.ForAll(stated => key.StartsWith(stated, StringComparison.Ordinal)))
                continue;
            if (!after.ForAll(cursor => string.CompareOrdinal(key, cursor) > 0))
                continue;

            if (heap.Count < limit) {
                heap.Enqueue((key, part, file), key);
            } else if (string.CompareOrdinal(key, heap.Peek().Key) < 0) {
                _ = heap.DequeueEnqueue((key, part, file), key);
                hasMore = true;
            } else {
                hasMore = true;
            }
        }

        List<(string Key, TPart Part, string File)> ordered = new(heap.Count);
        while (heap.Count > 0)
            ordered.Add(heap.Dequeue());
        ordered.Reverse();
        return (toSeq(ordered), hasMore);
    }

    private IO<Option<TItem>> ReadListedItem<TPart, TItem>((string Key, TPart Part, string File) row, Func<string, TPart, FilePath, FileStream, SidecarEntry, IO<TItem>> item)
        => IO.lift(FilePath.From(row.File)).Bind(path => OpenPinned(path)
                .Bind(opened => opened.Traverse(held => item(row.Key, row.Part, path, held.Stream, held.Entry)).As())
                .Bracket())
            | @catch(FilePublication.Missing, static _ => IO.pure(Option<TItem>.None));

    // --- [WRITES]

    internal IO<Unit> WriteStaged(StageEntry entry, StagedSource source)
        => from path in IO.lift(FilePath.From(Path.Join(_address.Root.To(), entry.StagedKey)))
           from confined in IO.lift(() => _address.Confined(path))
           from created in FilePublication.OffUi(FilePublication.Answered(path.Folder, IO.lift(() => Directory.CreateDirectory(path.Folder))))
           from written in source switch {
               StagedSource.Bytes { Data: var data } => FilePublication.Write(path, FilePublication.Writing(data), FileWriteMode.Overwrite, Contained),
               StagedSource.Writer { Encode: var encode } => FilePublication.Write(path, encode, FileWriteMode.Overwrite, Contained),
               StagedSource.Input { Open: var open } => FilePublication.Write(path,
                   dest => open().Using(src => IO.liftAsync(env => src.CopyToAsync(dest, env.Token).ToUnit())), FileWriteMode.Overwrite, Contained),
               StagedSource.File { Path: var file } => FilePublication.Write(path, Copied(file.Opened()), FileWriteMode.Overwrite, Contained),
               StagedSource.PathWriter { Write: var write, Suffix: var suffix } => FilePublication.WritePath(path, write, FileWriteMode.Overwrite, Contained, suffix),
           }
           select written;

    private static Func<Stream, IO<Unit>> Copied<T>(IO<T> opened) where T : Stream
        => stream => opened.Bind(source => IO.liftAsync(env => source.CopyToAsync(stream, env.Token).ToUnit())).Bracket();

    private static Func<Stream, IO<Unit>> CopiedVerified(FileStream source, SidecarEntry pinned)
        => destination => IO.lift(() => new DigestStream(
                source,
                pinned.Digest.Kind,
                limit: pinned.ByteCount < long.MaxValue ? Some(pinned.ByteCount + 1) : None,
                expected: pinned.Digest,
                leaveOpen: true,
                expectedLength: pinned.ByteCount))
            .Using(verified => IO.lift(() => source.Position = 0)
                .Bind(_ => IO.liftAsync(env => verified.CopyToAsync(destination, env.Token).ToUnit()))
                .Bind(_ => IO.lift(verified.Complete()))
                .Map(static _ => unit));

    internal static IO<T> Locked<T>(FolderPath folder, IO<T> body)
        => Serialized(folder.To(),
            (from created in FilePublication.OffUi(IO.lift(() => Directory.CreateDirectory(folder)))
             from lockPath in IO.lift(FilePath.From(Path.Join(folder.To(), FolderAddress.Lock)))
             from held in use(StageLock.WaitAcquire(lockPath, unlinkOnDispose: false))
             from value in body
             select value).Bracket());

    private static IO<T> Serialized<T>(string key, IO<T> body)
        => IO.env.Bind(scope => (
            from gates in s_gates.SwapIO(held => held.AddOrUpdate(key, static lease => (lease.Gate, Users: lease.Users + 1),
                (Gate: new Lazy<SemaphoreSlim>(static () => new SemaphoreSlim(1, 1)), Users: 1)))
            let gate = gates[key].Gate.Value
            from value in Entered(gate, body, scope).Ensuring(Left(key, gate))
            select value).Uninterrupted);

    private static IO<T> Entered<T>(SemaphoreSlim gate, IO<T> body, EnvIO scope)
        => IO.liftAsync(() => gate.WaitAsync(scope.Token).ToUnit())
            .Bind(_ => IO.liftVAsync(() => body.RunAsync(scope)).Ensuring(IO.lift(() => ignore(gate.Release()))));

    private static IO<Unit> Left(string key, SemaphoreSlim gate)
        => from remaining in s_gates.SwapIO(held => held[key] switch {
               { Users: 1 } => held.Remove(key),
               var lease => held.SetItem(key, (lease.Gate, Users: lease.Users - 1)),
           })
           from disposed in when(!remaining.ContainsKey(key), IO.lift(gate.Dispose)).As()
           select unit;

    private static IO<Unit> Deleted(FilePath path)
        => FilePublication.OffUi(IO.lift(() => File.Delete(path))
            .Bind(_ => IO.lift(Beside(path, FolderAddress.Meta)))
            .Bind(static meta => IO.lift(() => File.Delete(meta))));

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
        Option<Precondition> when, Option<int> schemaVersion, BlobHeaders headers, Option<FileReceipt> seal = default)
        => Locked(
            target.Folder,
            from found in current
            let prior = found.Map(static held => held.Entry)
            from tested in IO.lift(Tested(when, prior, target))
            from written in IO.lift(() => File.GetLastWriteTimeUtc(staged.Path).Ticks)
            from fileId in FilePublication.Identity(staged.Path)
            from valid in IO.lift(Fault.Unless(seal.ForAll(receipt => fileId.IsSome && receipt.FileId == fileId), DataReason.Corrupt, staged.Path))
            from stamp in Now
            let revision = seal.Bind(static receipt => receipt.Revision).IfNone(() => Revision.Next(stamp))
            let entry = new SidecarEntry(revision, schemaVersion, stamp, staged.ByteCount, written, staged.Digest, headers) { FileId = fileId }
            from meta in IO.lift(Beside(target, FolderAddress.Meta))
            from previousSidecar in FilePublication.Read(meta, Sidecar.Codec)
            from touched in Touched(target.Folder)
            from sidecar in FilePublication.Write(meta, new Sidecar(entry, prior), Sidecar.Codec, FileWriteMode.Overwrite, Contained)
            from content in FilePublication.PublishReady(
                    staged.Path,
                    target,
                    when.Exists(static held => held is Precondition.Absent) ? FileWriteMode.CreateNew : FileWriteMode.Overwrite,
                    Flushing)
                .IfFail(error => previousSidecar.Match(
                        Some: kept => FilePublication.Write(meta, kept, Sidecar.Codec, FileWriteMode.Overwrite, Contained),
                        None: () => FilePublication.OffUi(IO.lift(() => File.Delete(meta)) | @catch(FilePublication.Missing, static _ => IO.pure(unit))))
                    .Uninterrupted
                    .MapFail(cleanup => error + cleanup)
                    .Bind(_ => IO.fail<Unit>(error)))
            let obsolete = found.Filter(held => held.Path != target)
            from superseded in obsolete.Traverse(static held => Deleted(held.Path)).As()
            from flushedObsolete in when(obsolete.IsSome, Settled(target.Folder)).As()
            select entry);

    private IO<WriteOutcome<FileReceipt>> Deduplicated(FilePath path, string key, (FilePath Path, ContentDigest Digest, long ByteCount) staged, Error error)
        => OpenPinned(path)
            .Bind(opened =>
                from pinned in IO.lift(opened.ToFin(Fault.Of(DataReason.PreconditionFailed, key, inner: error)))
                from size in IO.lift(Fault.Unless(pinned.Entry.ByteCount == staged.ByteCount, DataReason.Corrupt, key))
                from actual in HashedStream(pinned.Stream, staged.Digest.Kind)
                from after in FilePublication.Identity(path)
                from stable in IO.lift(Fault.Unless(pinned.FileId.IsSome && pinned.FileId == after, DataReason.PreconditionFailed, key))
                from outcome in IO.lift(Fault.Unless(actual.Digest == staged.Digest && actual.ByteCount == staged.ByteCount, DataReason.Corrupt, key))
                    .Map<WriteOutcome<FileReceipt>>(_ => new WriteOutcome<FileReceipt>.Deduplicated(new FileReceipt(key, actual.ByteCount, actual.Digest, after, pinned.Entry.Revision)))
                select outcome)
            .Bracket();

    private IO<bool> Removed(FolderPath folder, IO<Option<(FilePath Path, SidecarEntry Entry)>> current, Option<Precondition> when)
        => IO.lift(() => _address.Confined(folder)).Bind(_ => Locked(
            folder,
            from found in current
            from tested in IO.lift(Tested(when, found.Map(static held => held.Entry), folder))
            from deleted in found.Traverse(static held => Deleted(held.Path)).As()
            from settled in Settled(folder)
            select found.IsSome));

    private IO<Unit> Settled(FolderPath folder) => FilePublication.Flushed(folder, Flushing).Bind(_ => Touched(folder));

    private IO<Unit> Touched(FolderPath folder) => _batch.Traverse(held => held.SwapIO(folders => folders.TryAdd(folder))).As().Map(static _ => unit);

    private IO<T> Batched<T>(Func<FolderInterpreter, IO<T>> staged)
        => IO.lift(static () => Atom(default(LanguageExt.HashSet<FolderPath>)))
            .Bind(touched => staged(new FolderInterpreter(Now, _address, _stages, Some(touched)))
                .Ensuring(touched.ValueIO.Bind(folders => FilePublication.Flushed(toSeq(folders), _address.Durability))));
}

file sealed class FileWatcher(FolderPath folder, Option<string> prefix) : IDisposable {
    private const int Capacity = 256;

    private readonly Lock _gate = new();
    private readonly Channel<Unit> _ready = Channel.CreateBounded<Unit>(new BoundedChannelOptions(1) {
        SingleReader = true,
        FullMode = BoundedChannelFullMode.DropWrite,
    });
    private readonly FileSystemWatcher _watcher = new(folder) {
        IncludeSubdirectories = true,
        NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size,
    };

    private Seq<(string Key, ChangeKind Kind, Option<string> Data)> _pending;
    private bool _completed;

    internal Source<(string Key, ChangeKind Kind, Option<string> Data)> Notices => new(
        (from ready in Source.lift(_ready).runSource
         from pending in IO.lift(Take)
         select pending)
        .Filter(static pending => !pending.IsEmpty)
        .Bind(static pending => pending.FoldMap(Source.pure).runSource));

    public void Dispose() {
        _watcher.Dispose();
        lock (_gate) {
            _pending = [];
            _completed = true;
            _ = _ready.Writer.TryComplete();
        }
    }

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
            InternalBufferOverflowException => Enqueue(("", ChangeKind.Invalidated, None)),
            var thrown => Fail(thrown),
        });
        _watcher.EnableRaisingEvents = true;
        return this;
    }

    private Seq<(string Key, ChangeKind Kind, Option<string> Data)> Take() {
        lock (_gate) {
            Seq<(string Key, ChangeKind Kind, Option<string> Data)> ready = _pending;
            _pending = [];
            return ready;
        }
    }

    private Unit Enqueue((string Key, ChangeKind Kind, Option<string> Data) notice) {
        lock (_gate) {
            if (_completed)
                return unit;

            _pending = _pending.Count >= Capacity
                ? [("", ChangeKind.Invalidated, None)]
                : _pending.Add(notice);
            _ = _ready.Writer.TryWrite(unit);
            return unit;
        }
    }

    private Unit Fail(Exception thrown) {
        lock (_gate) {
            _completed = true;
            _ = _ready.Writer.TryComplete(thrown);
            return unit;
        }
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

    private Unit Posted(Option<string> key, ChangeKind kind, Option<string> data) => key.Iter(held => ignore(Enqueue((held, kind, data))));
}
