using System.Collections.Generic;
using System.IO.Enumeration;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using System.Threading.Channels;
using LanguageExt.Traits.Domain;
using NodaTime;
using Rasm.Data.Documents;
using Rasm.Traversals;

namespace Rasm.Data.Files;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FolderAddress(FolderPath Root, Durability Durability = Durability.ContentAndDirectory) : StoreAddress {
    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => FilePublication.Answered(Root, IO.lift(() => Directory.CreateDirectory(Root)))
            .Map(StoreInterpreter (_) => new FolderInterpreter(now, this, AtomHashMap<Guid, FileStream>(), None));
}

internal sealed record SidecarEntry(Revision Revision, Option<int> SchemaVersion, Instant UpdatedAt, long ByteCount, long Written, ContentDigest Digest, BlobHeaders Headers);

internal sealed record Sidecar(SidecarEntry Current, Option<SidecarEntry> Prior);

[JsonSerializable(typeof(Sidecar))]
[JsonSerializable(typeof(StageManifest))]
internal sealed partial class FolderJson : JsonSerializerContext;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class FolderInterpreter(IO<Instant> now, FolderAddress address, AtomHashMap<Guid, FileStream> stages, Option<Atom<LanguageExt.HashSet<FolderPath>>> batch)
    : StoreInterpreter(now) {
    private sealed record StageFiles(FolderPath Folder, FilePath Manifest, FilePath Lock);

    internal const string Meta = ".meta";
    internal const string Manifest = ".manifest";
    internal const string Lock = ".lock";

    private static readonly FrozenSet<string> s_hidden = FrozenSet.Create(StringComparer.OrdinalIgnoreCase, Meta, Manifest, Lock, FilePublication.Temporary.To());
    private static readonly JsonSerializerOptions s_json = StoreCodec.JsonOptions(FolderJson.Default);
    private static readonly StoreCodec<Sidecar> s_sidecar = (JsonTypeInfo<Sidecar>)s_json.GetTypeInfo(typeof(Sidecar));
    private static readonly StoreCodec<StageManifest> s_manifest = (JsonTypeInfo<StageManifest>)s_json.GetTypeInfo(typeof(StageManifest));
    private static readonly AtomHashMap<string, SemaphoreSlim> s_gates = AtomHashMap<string, SemaphoreSlim>();
    private static readonly FileStreamOptions s_sequential = new() { Options = FileOptions.Asynchronous | FileOptions.SequentialScan };

    // --- [LIFECYCLE]

    private Durability Contained
        => address.Durability switch {
            Durability.Atomic => Durability.Atomic,
            Durability.Content or Durability.ContentAndDirectory => Durability.Content,
        };

    private Durability Flushing => batch.IsSome ? Contained : address.Durability;

    public override ValueTask DisposeAsync() => stages.Values.Iter(static gate => gate.Dispose()).Return(base.DisposeAsync);

    // --- [SCOPES]

    protected internal override Fin<Unit> Accepts(Scope scope)
        => scope switch {
            Scope.Batch => unit,
            Scope.ReadTransaction or Scope.WriteTransaction => base.Accepts(scope),
        };

    protected internal override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => Batched(scoped => IO.lift(() => plan(scoped)).Bind(static stage => stage)).Bind(static read => read);

    // --- [DOCUMENTS]

    protected internal override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => Documents(collection, key).Map(document => FilePublication.Answered(key, Probed(document.Rows, static row => row.Path).Bind(found => found
                .Traverse(held => IO.liftAsync(env => File.ReadAllBytesAsync(held.Row.Path, env.Token)).Map(bytes => new Stored<EncodedBytes>(
                    key,
                    new EncodedBytes(held.Row.Kind, bytes),
                    held.Entry.Revision,
                    held.Entry.UpdatedAt,
                    held.Entry.ByteCount,
                    held.Entry.SchemaVersion)))
                .As()))
            .Staged());

    protected internal override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => (Versionless(when), Documents(collection, key), Resolved<FilePath>($"{collection}/{key}", Extension(content.Kind)))
            .Apply((_, document, target) => FilePublication.Answered(target, Digested(
                    document.Folder,
                    DigestKind.XxHash128,
                    FilePublication.Writing(content.Bytes),
                    staged => Placed(staged, target, Probed(document.Rows.Map(static row => row.Path), identity), when, version, new BlobHeaders())))
                .Map(static entry => entry.Revision)
                .Staged())
            .As();

    protected internal override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => (Versionless(when), Documents(collection, key))
            .Apply((_, document) => FilePublication.Answered(key, Removed(document.Folder, Probed(document.Rows.Map(static row => row.Path), identity), when)).Staged())
            .As();

    protected internal override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Option<string> prefix, Option<int> limit)
        => Resolved<FolderPath>(collection).Map(folder => FilePublication.Answered(collection, Listed(
                folder,
                SearchOption.TopDirectoryOnly,
                Unsuffixed,
                prefix,
                limit,
                static (stored, held) => new Stored<Unit>(stored, unit, held.Revision, held.UpdatedAt, held.ByteCount, held.SchemaVersion)))
            .Staged());

    // --- [BLOBS]

    protected internal override Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key)
        => Resolved<FilePath>(key).Map(path => FilePublication.Answered(key, Entry(path).Map(found => found.Map(held => Described(key, held)))).Staged());

    protected internal override Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read)
        => Resolved<FilePath>(key).Map(path => FilePublication.Answered(key, Entry(path).Bind(found => found
                .Traverse(held => IO.lift(Fin<Stream> () => read switch {
                    BlobRead.Full => new FileStream(path, s_sequential),
                    BlobRead.Verified => new DigestStream(new FileStream(path, s_sequential), held.Digest.Kind, expected: Some(held.Digest)),
                    BlobRead.Range { Offset: var offset } when offset < 0 || offset >= held.ByteCount => Fault.Of(DataReason.RangeNotSatisfiable, (Key: key, Offset: offset, held.ByteCount)),
                    BlobRead.Range { Offset: var offset, Length: var length } => length.Fold<Stream>(
                        new FileStream(path, s_sequential) { Position = offset },
                        static (content, count) => new DigestStream(content, DigestKind.XxHash128, limit: count)),
                }).Map(content => (Meta: Described(key, held), Content: content)))
                .As()))
            .Staged());

    protected internal override Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => (Versionless(when),
                source switch {
                    BlobSource.Bytes { Data: var data } => Fin.Succ((Encode: FilePublication.Writing(data), Headers: IO.pure(headers))),
                    BlobSource.Writer { Encode: var encode } => (encode, IO.pure(headers)),
                    BlobSource.File { Path: var path } => (Copied(path), IO.pure(headers)),
                    BlobSource.Stored { Key: var key } => Resolved<FilePath>(key).Map(path => (
                        Copied(path),
                        Entry(path)
                            .Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, key))))
                            .Map(held => headers == new BlobHeaders() ? held.Headers : headers))),
                },
                target switch {
                    BlobTarget.Named { Key: var key } => Resolved<FilePath>(key).Map(path => (Folder: path.Folder, Kind: DigestKind.XxHash128, When: when, Key: string (ContentDigest _) => key)),
                    BlobTarget.ContentAddressed { Prefix: var prefix, Digest: var kind } => Resolved<FolderPath>(prefix).Map(folder => (
                        Folder: folder,
                        Kind: kind,
                        When: Some<Precondition>(new Precondition.Absent()),
                        Key: string (ContentDigest digest) => $"{prefix}/{digest.Hex}")),
                })
            .Apply((_, sourced, placed) => FilePublication.Answered(placed.Folder, sourced.Headers.Bind(kept => Digested(placed.Folder, placed.Kind, sourced.Encode, staged => map(
                    (Key: placed.Key(staged.Digest), Staged: staged),
                    (key, held) => from path in IO.lift(Resolved<FilePath>(key))
                                   from revision in Placed(held, path, Probed(Seq(path), identity), placed.When, None, kept)
                                       .Map(static entry => Some(entry.Revision))
                                       .Catch(error => target is BlobTarget.ContentAddressed && Reasoned(error, DataReason.Taken), static _ => IO.pure(Option<Revision>.None))
                                   from fileId in FilePublication.Identity(path)
                                   select new WriteOutcome<FileReceipt>(new FileReceipt(key, held.ByteCount, held.Digest, fileId, revision), revision.IsNone)))))
                .Staged())
            .As();

    protected internal override Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when)
        => (Versionless(when), Resolved<FilePath>(key)).Apply((_, path) => FilePublication.Answered(key, Removed(path.Folder, Probed(Seq(path), identity), when)).Staged()).As();

    protected internal override Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Option<string> prefix, Option<int> limit)
        => FilePublication.Answered(address.Root, Listed(address.Root, SearchOption.AllDirectories, static name => Some(name), prefix, limit, Described)).Staged();

    // --- [STAGES]

    protected internal override Fin<IO<IO<StageManifest>>> PrepareStage(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => (Stage(stageId, prefix),
                entries
                    .Map(entry => new StageEntry(entry.RelativeName, $"{prefix}/{stageId:N}/{entry.RelativeName}", entry.DestinationKey))
                    .Traverse(entry => (Resolved<FilePath>(entry.StagedKey), Resolved<FilePath>(entry.DestinationKey)).Apply((_, _) => entry).As())
                    .As(),
                toSeq(entries
                        .CountBy(static entry => entry.RelativeName, StringComparer.OrdinalIgnoreCase)
                        .Concat(entries.CountBy(static entry => entry.DestinationKey, StringComparer.OrdinalIgnoreCase)))
                    .Traverse(static count => Fault.Unless(count.Value is 1, DataReason.Invalid, (Entry: count.Key, Uses: count.Value)))
                    .As())
            .Apply((stage, staged, _) => FilePublication.Answered(stage.Folder,
                    from created in IO.lift(() => Directory.CreateDirectory(stage.Folder))
                    from gate in IO.lift(() => new FileStream(stage.Lock, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None))
                    from held in IO.lift(() => stages.AddOrUpdate(stageId, gate))
                    from manifest in Stated(stage, new StageManifest(stageId, prefix, staged, new StageState.Prepared()), FileWriteMode.CreateNew)
                        .IfFail(error => Unlocked(stageId, stage).Bind(_ => IO.fail<StageManifest>(Reasoned(error, DataReason.Taken)
                            ? Fault.Of(DataReason.PreconditionFailed, (Stage: stageId, Prefix: prefix), inner: error)
                            : error)))
                    select manifest)
                .Staged())
            .As();

    protected internal override Fin<IO<IO<StageManifest>>> SealStage(Guid stageId, string prefix, DigestKind digest)
        => Stage(stageId, prefix).Map(stage => FilePublication.Answered(stage.Folder, Gated(stageId, stage,
                from manifest in Manifested(stage)
                from prepared in IO.lift(Fault.Unless(manifest.State is StageState.Prepared, DataReason.PreconditionFailed, (Stage: stageId, manifest.State)))
                from staged in IO.lift(manifest.Entries.Traverse(entry => Resolved<FilePath>(entry.StagedKey).Map(path => (Entry: entry, Path: path))).As())
                from receipts in staged.MapM(row =>
                    from hashed in FileReceipt.Hashed(row.Path, digest)
                    from flushed in (address.Durability switch {
                        Durability.Atomic => IO.pure(unit),
                        Durability.Content or Durability.ContentAndDirectory => use(() => File.OpenHandle(row.Path, FileMode.Open, FileAccess.ReadWrite))
                            .Bind(static handle => IO.lift(() => RandomAccess.FlushToDisk(handle)))
                            .Bracket(),
                    })
                    from identity in FilePublication.Identity(row.Path)
                    select new FileReceipt(row.Entry.DestinationKey, hashed.ByteCount, hashed.Digest, identity))
                from settled in staged.Map(static row => row.Path.Folder).Distinct().MapM(Settled)
                from stated in Stated(stage, manifest with { State = new StageState.Sealed(receipts) }, FileWriteMode.Overwrite)
                select stated))
            .Staged());

    protected internal override Fin<IO<IO<StageManifest>>> CommitStage(Guid stageId, string prefix, Option<Precondition> when)
        => (Versionless(when), Stage(stageId, prefix))
            .Apply((_, stage) => FilePublication.Answered(stage.Folder, Closed(stageId, stage, Committed(stageId, stage, when))).Staged())
            .As();

    protected internal override Fin<IO<IO<Unit>>> DiscardStage(Guid stageId, string prefix)
        => Stage(stageId, prefix).Map(stage => FilePublication.Answered(stage.Folder, Closed(stageId, stage,
                from manifest in Manifested(stage)
                from open in IO.lift(Fault.Unless(manifest.State is not StageState.Committed, DataReason.PreconditionFailed, (Stage: stageId, manifest.State)))
                from cleaned in Cleaned(stage)
                select unit))
            .Staged());

    protected internal override Fin<IO<IO<Seq<StageManifest>>>> RecoverStages(string prefix, Option<Precondition> when)
        => (Versionless(when), Resolved<FolderPath>(prefix))
            .Apply((_, folder) => FilePublication.Answered(folder, IO.lift(() => toSeq(Directory.EnumerateFileSystemEntries(folder))
                        .Choose(static entry => Guid.TryParseExact(Path.GetFileNameWithoutExtension(entry), "N", out Guid stageId) ? Some(stageId) : None)
                        .Distinct()
                        .Filter(stageId => !stages.ContainsKey(stageId))
                        .Strict())
                    .Catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(Seq<Guid>()))
                    .Bind(found => found.MapM(stageId => IO.lift(Stage(stageId, prefix)).Bind(stage => Closed(stageId, stage, FilePublication.Read(stage.Manifest, s_manifest)
                            .Bind(manifest => manifest
                                .Filter(static held => held.State is StageState.Sealed)
                                .Map(_ => Committed(stageId, stage, when).Map(Some))
                                .IfNone(() => Cleaned(stage).Map(static _ => Option<StageManifest>.None))))
                        .Catch(static error => Reasoned(error, DataReason.Unavailable), static _ => IO.pure(Option<StageManifest>.None)))
                        .Map(static recovered => Fin.Succ(recovered))
                        .IfFail(static error => Fin.Fail<Option<StageManifest>>(error))))
                    .Bind(static attempts => IO.lift(attempts.Traverse(static attempt => attempt).As()))
                    .Map(static manifests => manifests.Somes()))
                .Staged())
            .As();

    // --- [NOTICES]

    protected internal override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => Resolved<FolderPath>(channel).Map(folder => FilePublication.Answered(folder, IO.lift(() => Directory.CreateDirectory(folder)))
            .Map(_ => MonadIO
                .liftIO<Source, IAsyncEnumerable<ChangeNotice>>(
                    from watcher in use(() => new FileWatcher(folder, channel, prefix, Now).Started())
                    from token in IO.token
                    select watcher.Notices.ReadAllAsync(token))
                .As()
                .Bind(static notices => Source.lift(notices)))
            .Staged());

    // --- [KEYS]

    internal static bool Concealed(FolderPath folder, string relative)
        => Hidden(relative)
            || toSeq(relative.Split('/'))
                .Scan(folder.To(), static (parent, segment) => Path.Join(parent, segment))
                .Tail
                .Exists(static stage => File.Exists(stage + Manifest) || File.Exists(stage + Lock));

    internal static Option<string> Unsuffixed(string name)
        => toSeq(CodecKind.Items).Exists(kind => Path.GetExtension(name.AsSpan()).Equals(Extension(kind), StringComparison.OrdinalIgnoreCase)) ? Some(Path.ChangeExtension(name, null)) : None;

    private static bool Hidden(ReadOnlySpan<char> name) => s_hidden.GetAlternateLookup<ReadOnlySpan<char>>().Contains(Path.GetExtension(name));

    private static string Extension(CodecKind kind) => $"{FileExtension.Mark}{kind.Key}";

    private static FilePath Beside(FilePath path, string suffix) => FilePath.Create(path.To() + suffix);

    private static bool Reasoned(Error error, DataReason reason) => error.Filter<Fault<DataReason>>().Head is Fault<DataReason> fault && fault.Reason == Some(reason);

    private static Fin<Unit> Versionless(Option<Precondition> when)
        => Fault.Unless(when.ForAll(static held => held is not Precondition.AtVersion), DataReason.Unsupported, (Engine: typeof(FolderAddress), When: when));

    private static Fin<Unit> Tested(Option<Precondition> when, Option<SidecarEntry> current, object subject)
        => when
            .Traverse(held => held switch {
                Precondition.Absent => Fault.Unless(current.IsNone, DataReason.Taken, subject),
                Precondition.Exists => Fault.Unless(current.IsSome, DataReason.NotFound, subject),
                Precondition.Matching { Revision: var revision } => Fault.Unless(current.Exists(entry => entry.Revision == revision), DataReason.Conflict, (Subject: subject, Revision: revision)),
                Precondition.AtVersion => Versionless(when),
            })
            .As()
            .Map(static _ => unit);

    private static BlobMeta Described(string key, SidecarEntry entry) => new(key, entry.ByteCount, Some(entry.Digest), entry.Revision, entry.UpdatedAt, entry.Headers);

    private Fin<T> Resolved<T>(string key, string suffix = "") where T : DomainType<T, string>
        => toSeq(key.Split('/'))
            .Traverse(segment => NamePart.From(segment).Bind(part => Fault.Unless(
                string.Equals(part.To(), segment, StringComparison.Ordinal) && !Hidden(segment),
                DataReason.Invalid,
                (Key: key, Segment: segment)).Map(_ => segment)))
            .As()
            .Bind(segments => T.From(Path.Join([address.Root.To(), .. segments]) + suffix));

    private Fin<(FolderPath Folder, Seq<(CodecKind Kind, FilePath Path)> Rows)> Documents(string collection, string key)
        => (Resolved<FilePath>($"{collection}/{key}"),
                toSeq(CodecKind.Items).Traverse(kind => Resolved<FilePath>($"{collection}/{key}", Extension(kind)).Map(path => (Kind: kind, Path: path))).As())
            .Apply(static (stem, rows) => (stem.Folder, Rows: rows))
            .As();

    private Fin<StageFiles> Stage(Guid stageId, string prefix)
        => Resolved<FilePath>($"{prefix}/{stageId:N}").Bind(static path => FolderPath.From(path.To()).Map(folder => new StageFiles(folder, Beside(path, Manifest), Beside(path, Lock))));

    // --- [ENTRIES]

    private static IO<Option<SidecarEntry>> Matched(FilePath path, long bytes, long written)
        => FilePublication.Read(Beside(path, Meta), s_sidecar)
            .Map(found => found.Bind(sidecar => sidecar.Current.Cons(sidecar.Prior.ToSeq()).Find(entry => entry.ByteCount == bytes && entry.Written == written)));

    private IO<Option<SidecarEntry>> Entry(FilePath path)
        => IO.lift(Fin<Option<(long ByteCount, DateTime At)>> () => new FileInfo(path) switch {
                { Exists: false } => Option<(long ByteCount, DateTime At)>.None,
            var info => Fault.Unless(
                    Optional(info.ResolveLinkTarget(returnFinalTarget: true)).ForAll(target => Path.GetRelativePath(address.Root, target.FullName) is var relative
                        && !Path.IsPathRooted(relative)
                        && relative != ".."
                        && !relative.StartsWith($"..{Path.DirectorySeparatorChar}", StringComparison.Ordinal)),
                    DataReason.AccessDenied,
                    path)
                .Map(_ => Some((ByteCount: info.Length, At: info.LastWriteTimeUtc))),
        })
            .Bind(stat => stat
                .Traverse(held => Matched(path, held.ByteCount, held.At.Ticks)
                    .Bind(first => iff(first.IsSome, IO.pure(first), Matched(path, held.ByteCount, held.At.Ticks)).As())
                    .Bind(matched => matched
                        .Map(static entry => IO.pure(entry))
                        .IfNone(() => FileReceipt.Hashed(path, DigestKind.XxHash128).Map(hashed => new SidecarEntry(
                            Revision.Create(hashed.Digest.Hex),
                            None,
                            held.At.ToInstant(),
                            held.ByteCount,
                            held.At.Ticks,
                            hashed.Digest,
                            new BlobHeaders())))))
                .As());

    private IO<Option<(T Row, SidecarEntry Entry)>> Probed<T>(Seq<T> rows, Func<T, FilePath> path)
        => rows.FoldM(
            Option<(T Row, SidecarEntry Entry)>.None,
            (found, row) => iff(found.IsSome, IO.pure(found), Entry(path(row)).Map(entry => entry.Map(held => (Row: row, Entry: held)))).As());

    private IO<Seq<TItem>> Listed<TItem>(FolderPath folder, SearchOption depth, Func<string, Option<string>> keyed, Option<string> prefix, Option<int> limit,
        Func<string, SidecarEntry, TItem> item)
        => IO.lift(() => toSeq(new FileSystemEnumerable<string>(
                folder,
                static (ref FileSystemEntry entry) => entry.ToFullPath(),
                new EnumerationOptions { RecurseSubdirectories = depth is SearchOption.AllDirectories, IgnoreInaccessible = false, AttributesToSkip = FileAttributes.None }) {
            ShouldIncludePredicate = static (ref FileSystemEntry entry) => !entry.IsDirectory && !Hidden(entry.FileName),
            ShouldRecursePredicate = (ref FileSystemEntry entry) => entry.ToFullPath() is var stage
                && !File.Exists(stage + Manifest)
                && !File.Exists(stage + Lock)
                && Path.GetRelativePath(folder, stage).Replace(Path.DirectorySeparatorChar, '/') + '/' is var reach
                && prefix.ForAll(stated => stated.StartsWith(reach, StringComparison.Ordinal) || reach.StartsWith(stated, StringComparison.Ordinal)),
        }).Strict())
            .Catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(Seq<string>()))
            .Bind(files => IO.lift(() => toSeq(limit.Fold(
                    files
                        .Map(file => (File: file, Relative: Path.GetRelativePath(folder, file).Replace(Path.DirectorySeparatorChar, '/')))
                        .Choose(row => keyed(row.Relative).Map(key => (Key: key, row.File)))
                        .Filter(row => prefix.ForAll(stated => row.Key.StartsWith(stated, StringComparison.Ordinal)))
                        .OrderBy(static row => row.Key, StringComparer.Ordinal)
                        .AsEnumerable(),
                    static (rows, count) => rows.Take(count)))
                .Traverse(static row => FilePath.From(row.File).Map(path => (row.Key, Path: path)))
                .As()))
            .Bind(rows => rows.MapM(row => Entry(row.Path).Map(found => found.Map(held => item(row.Key, held)))))
            .Map(static found => found.Somes());

    // --- [WRITES]

    private static Func<Stream, IO<Unit>> Copied(FilePath path)
        => stream => path.Opened().Bind(source => IO.liftAsync(env => source.CopyToAsync(stream, env.Token).ToUnit())).Bracket();

    private static IO<T> Locked<T>(FolderPath folder, IO<T> body)
        => (from created in IO.lift(() => Directory.CreateDirectory(folder))
            from gate in use(
                IO.lift(() => s_gates.FindOrAdd(folder.To(), static () => new SemaphoreSlim(1, 1))).Bind(static gate => IO.liftAsync(env => gate.WaitAsync(env.Token).ToUnit()).Map(_ => gate)),
                static gate => IO.lift(() => ignore(gate.Release())))
            from held in use(() => new FileStream(Path.Join(folder.To(), Lock), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None))
            from value in body
            select value).Bracket();

    private static IO<Unit> Deleted(FilePath path) => IO.lift(() => File.Delete(path)).Bind(_ => IO.lift(() => File.Delete(Beside(path, Meta))));

    private IO<T> Digested<T>(FolderPath folder, DigestKind digest, Func<Stream, IO<Unit>> encode, Func<(FilePath Path, ContentDigest Digest, long ByteCount), IO<T>> publish)
        => FilePublication.Staged(
            folder,
            address.Durability,
            stream => use(() => new DigestStream(stream, digest)).Bind(hashing => encode(hashing).Map(_ => (hashing.Digest, ByteCount: hashing.Position))),
            (path, hashed) => publish((path, hashed.Digest, hashed.ByteCount)));

    private IO<SidecarEntry> Placed((FilePath Path, ContentDigest Digest, long ByteCount) staged, FilePath target, IO<Option<(FilePath Path, SidecarEntry Entry)>> current,
        Option<Precondition> when, Option<int> schemaVersion, BlobHeaders headers)
        => from written in IO.lift(() => File.GetLastWriteTimeUtc(staged.Path).Ticks)
           from stamp in Now
           from placed in Locked(
               target.Folder,
               from found in current
               let prior = found.Map(static held => held.Entry)
               from tested in IO.lift(Tested(when, prior, target))
               let entry = new SidecarEntry(Revision.Create(staged.Digest.Hex), schemaVersion, stamp, staged.ByteCount, written, staged.Digest, headers)
               from sidecar in FilePublication.Write(Beside(target, Meta), new Sidecar(entry, prior), s_sidecar, FileWriteMode.Overwrite, Contained)
               from content in FilePublication.Publish(
                   staged.Path,
                   target,
                   when.Exists(static held => held is Precondition.Absent) ? FileWriteMode.CreateNew : FileWriteMode.Overwrite,
                   Flushing)
               from superseded in found.Filter(held => held.Path != target).Traverse(static held => Deleted(held.Path)).As()
               from touched in Touched(target.Folder)
               select entry)
           select placed;

    private IO<bool> Removed(FolderPath folder, IO<Option<(FilePath Path, SidecarEntry Entry)>> current, Option<Precondition> when)
        => Locked(
            folder,
            from found in current
            from tested in IO.lift(Tested(when, found.Map(static held => held.Entry), folder))
            from deleted in found.Traverse(static held => Deleted(held.Path)).As()
            from settled in Settled(folder)
            select found.IsSome);

    private IO<Unit> Settled(FolderPath folder) => FilePublication.Flushed(folder, Flushing).Bind(_ => Touched(folder));

    private IO<Unit> Touched(FolderPath folder) => batch.Traverse(held => held.SwapIO(folders => folders.TryAdd(folder))).As().Map(static _ => unit);

    private IO<T> Batched<T>(Func<FolderInterpreter, IO<T>> staged)
        => from touched in IO.lift(static () => Atom(default(LanguageExt.HashSet<FolderPath>)))
           from value in staged(new FolderInterpreter(Now, address, stages, Some(touched)))
           from flushed in toSeq(touched.Value).MapM(folder => FilePublication.Flushed(folder, address.Durability))
           select value;

    // --- [STAGING]

    private static IO<StageManifest> Manifested(StageFiles stage)
        => FilePublication.Read(stage.Manifest, s_manifest).Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, stage.Manifest))));

    private static IO<Unit> Cleaned(StageFiles stage)
        => IO.lift(() => Directory.Delete(stage.Folder, recursive: true))
            .Catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(unit))
            .Bind(_ => IO.lift(() => File.Delete(stage.Manifest)));

    private IO<StageManifest> Stated(StageFiles stage, StageManifest manifest, FileWriteMode mode)
        => FilePublication.Write(stage.Manifest, manifest, s_manifest, mode, Flushing).Bind(_ => Touched(stage.Manifest.Folder)).Map(_ => manifest);

    private IO<T> Gated<T>(Guid stageId, StageFiles stage, IO<T> body)
        => iff(
                IO.lift(() => stages.ContainsKey(stageId)),
                body,
                use(FilePublication.Answered(stage.Lock, IO.lift(() => new FileStream(stage.Lock, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None)))).Bind(_ => body).Bracket())
            .As();

    private IO<T> Closed<T>(Guid stageId, StageFiles stage, IO<T> body) => Gated(stageId, stage, body).Bind(value => Unlocked(stageId, stage).Map(_ => value));

    private IO<Unit> Unlocked(Guid stageId, StageFiles stage)
        => IO.lift(() => stages.Find(stageId).Iter(static gate => gate.Dispose()))
            .Bind(_ => IO.lift(() => stages.Remove(stageId)))
            .Bind(_ => IO.lift(() => File.Delete(stage.Lock)));

    private IO<StageManifest> Committed(Guid stageId, StageFiles stage, Option<Precondition> when)
        => from manifest in Manifested(stage)
           from receipts in IO.lift(manifest.State switch {
               StageState.Sealed { Receipts: var held } => Fin.Succ(held),
               StageState.Prepared or StageState.Committed => Fault.Of(DataReason.PreconditionFailed, (Stage: stageId, manifest.State)),
           })
           from rows in IO.lift(manifest.Entries
               .Zip(receipts)
               .Traverse(row => (Resolved<FilePath>(row.First.StagedKey), Resolved<FilePath>(row.First.DestinationKey))
                   .Apply((staged, destination) => (Staged: staged, Destination: destination, Receipt: row.Second))
                   .As())
               .As())
           from checks in rows.MapM(row => iff(
                   row.Receipt.Owns(row.Destination),
                   IO.pure(Fin.Succ(Option<(FilePath Staged, FilePath Destination, FileReceipt Receipt)>.None)),
                   (Entry(row.Destination), row.Receipt.Owns(row.Staged))
                       .Apply((current, ready) => (Tested(when, current, row.Destination), Fault.Unless(ready, DataReason.Corrupt, row.Staged)).Apply((_, _) => Some(row)).As())
                       .As())
               .As()
               .IfFail(static error => Fin.Fail<Option<(FilePath Staged, FilePath Destination, FileReceipt Receipt)>>(error)))
           from moves in IO.lift(checks.Traverse(static check => check).As())
           from placed in Batched(scoped => moves
               .Somes()
               .MapM(move => scoped.Placed(
                   (move.Staged, move.Receipt.Digest, move.Receipt.ByteCount),
                   move.Destination,
                   scoped.Probed(Seq(move.Destination), identity),
                   when,
                   None,
                   new BlobHeaders())))
           from stated in Stated(stage, manifest with { State = new StageState.Committed(receipts) }, FileWriteMode.Overwrite)
           from cleaned in Cleaned(stage)
           select stated;
}

file sealed class FileWatcher(FolderPath folder, string channel, Option<string> prefix, IO<Instant> now) : IDisposable {
    private readonly Channel<ChangeNotice> _notices = Channel.CreateUnbounded<ChangeNotice>(new UnboundedChannelOptions { SingleReader = true });
    private readonly FileSystemWatcher _watcher = new(folder) {
        IncludeSubdirectories = true,
        NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size,
    };

    internal ChannelReader<ChangeNotice> Notices => _notices.Reader;

    public void Dispose() {
        _watcher.Dispose();
        _ = _notices.Writer.TryComplete();
    }

    internal FileWatcher Started() {
        _watcher.Created += (_, change) => Posted(Key(change.FullPath), Directory.Exists(change.FullPath) ? ChangeKind.Invalidated : ChangeKind.Upserted, None);
        _watcher.Changed += (_, change) => Posted(Key(change.FullPath).Filter(_ => !Directory.Exists(change.FullPath)), ChangeKind.Upserted, None);
        _watcher.Deleted += (_, change) => Posted(Key(change.FullPath), ChangeKind.Deleted, None);
        _watcher.Renamed += (_, change) => ignore((Key(change.FullPath), Key(change.OldFullPath), Directory.Exists(change.FullPath)) switch {
            ( { IsSome: true } key, var old, true) => Posted(key, ChangeKind.Invalidated, old),
            ( { IsSome: true } key, { IsSome: true } old, false) => Posted(key, ChangeKind.Renamed, old),
            ( { IsSome: true } key, _, false) => Posted(key, ChangeKind.Upserted, None),
            (_, var old, _) => Posted(old, ChangeKind.Deleted, None),
        });
        _watcher.Error += (_, failure) => ignore(failure.GetException() switch {
            InternalBufferOverflowException => _notices.Writer.TryWrite(new ChangeNotice(channel, string.Empty, ChangeKind.Invalidated, None, now.Run())),
            var thrown => _notices.Writer.TryComplete(thrown),
        });
        _watcher.EnableRaisingEvents = true;
        return this;
    }

    private Option<string> Key(string path)
        => Some(Path.GetRelativePath(folder, path).Replace(Path.DirectorySeparatorChar, '/'))
            .Filter(relative => !FolderInterpreter.Concealed(folder, relative))
            .Map(static relative => FolderInterpreter.Unsuffixed(relative).IfNone(relative))
            .Filter(key => prefix.ForAll(stated => key.StartsWith(stated, StringComparison.Ordinal)));

    private Unit Posted(Option<string> key, ChangeKind kind, Option<string> data)
        => key.Iter(held => ignore(_notices.Writer.TryWrite(new ChangeNotice(channel, held, kind, data, now.Run()))));
}
