using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using GrasshopperIO;
using GrasshopperIO.DataBase;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ArchiveMessages(Seq<string> Notes, Seq<string> Warnings, Seq<string> Errors) {
    public bool HasNotes => !Notes.IsEmpty;
    public bool HasWarnings => !Warnings.IsEmpty;
    public bool HasErrors => !Errors.IsEmpty;
}

public sealed record EmbeddedAsset(string Path, Rasm.Data.ContentDigest Digest, int ByteCount);

public sealed record IoIdDiagnostic(Guid Id, Type Candidate, Option<Type> Registered) {
    public bool IsConflict => Registered.Exists(existing => existing != Candidate);
}

public sealed record OpaqueNode(string Name, ReadOnlyMemory<byte> Serialised) {
    public static Fin<OpaqueNode> Capture(Node node, Option<string> pathHint = default)
        => Try.lift(() => GrasshopperIO.IO.WriteNodeToByteArray(node, pathHint.ValueUnsafe())).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unwritable, node.Name, inner: error))
            .Map(bytes => new OpaqueNode(node.Name.ToString(), bytes));

    public static Fin<Option<OpaqueNode>> CaptureChild(Node parent, Name name, Option<string> pathHint = default)
        => Optional(parent.FindNode(name)).Traverse(child => Capture(child, pathHint)).As();

    public Fin<Unit> AttachTo(Node parent)
        => Fault.Unless(!Serialised.IsEmpty, RhinoReason.Invalid, Name)
            .Bind(_ => Try.lift(() => { parent.AddSerialisedNode(Serialised.ToArray()); }).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unwritable, Name, inner: error)));

    public Fin<Node> Materialise(Option<string> pathHint = default)
        => Fault.Unless(!Serialised.IsEmpty, RhinoReason.Invalid, Name)
            .Bind(_ => Try.lift(() => GrasshopperIO.IO.ReadNodeFromByteArray(Serialised.ToArray(), pathHint.ValueUnsafe())).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unreadable, Name, inner: error)));
}

public sealed record StorableCodec<T>(
    string Name,
    int Version,
    Rasm.Data.StoreCodec<T> Codec,
    int MinimumVersion = 0,
    Seq<Func<JsonNode, Fin<JsonNode>>> Migrations = default) where T : notnull {
    public Fin<Unit> Write(IWriter writer, T value)
        => from valid in Validated()
           from encoded in Codec.Encode(value)
           from written in Try.lift(() => {
               IWriter child = writer.CreateWriter(Name);
               child.Integer32(StorableCodec.VersionItem, Version);
               child.String(StorableCodec.KindItem, encoded.Kind.Key);
               child.Integer8Array(StorableCodec.BytesItem, encoded.Bytes.ToArray());
           }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, Name, inner: error))
           select written;

    public Fin<Unit> WriteEnvelope(Node parent, Rasm.Data.Envelope<T, OpaqueNode> envelope)
        => envelope switch {
            Rasm.Data.Envelope<T, OpaqueNode>.Decoded { Value: var value } => Write(parent, value),
            Rasm.Data.Envelope<T, OpaqueNode>.Absent => unit,
            Rasm.Data.Envelope<T, OpaqueNode>.Newer { Raw: var raw } => raw.AttachTo(parent),
        };

    public Fin<Rasm.Data.Envelope<T, OpaqueNode>> Read(IReader reader)
        => from valid in Validated()
           from envelope in Optional(reader.FindReader(Name)).Match(
               None: static () => Fin.Succ<Rasm.Data.Envelope<T, OpaqueNode>>(new Rasm.Data.Envelope<T, OpaqueNode>.Absent()),
               Some: child =>
                   from raw in Try.lift(() => (
                           Version: child.Integer32(StorableCodec.VersionItem),
                           Kind: child.String(StorableCodec.KindItem),
                           Bytes: child.Integer8Array(StorableCodec.BytesItem)))
                       .Run()
                       .MapFail(error => Fault.Of(RhinoReason.Unreadable, Name, inner: error))
                   from result in raw.Version switch {
                       var stored when stored > Version => child is Node childNode
                           ? OpaqueNode.Capture(childNode).Map<Rasm.Data.Envelope<T, OpaqueNode>>(static opaque => new Rasm.Data.Envelope<T, OpaqueNode>.Newer(opaque))
                           : Fault.Of(RhinoReason.Unsupported, (Name, Stored: stored, Current: Version)),
                       var stored when stored < MinimumVersion => Fin.Succ<Rasm.Data.Envelope<T, OpaqueNode>>(new Rasm.Data.Envelope<T, OpaqueNode>.Absent()),
                       var stored => (Rasm.Data.CodecKind.TryGet(raw.Kind, out Rasm.Data.CodecKind? kind)
                               ? Fin.Succ(kind)
                               : Fault.Of(RhinoReason.Unreadable, (Name, Kind: raw.Kind)))
                           .Bind(resolved => stored == Version
                               ? Codec.Decode(new Rasm.Data.EncodedBytes(resolved, raw.Bytes))
                               : resolved == Rasm.Data.CodecKind.Json
                                   ? from root in DictionaryCodec.Decoded(Name, () => JsonNode.Parse(raw.Bytes))
                                     let needed = Version - stored
                                     from enough in Fault.Unless(needed <= Migrations.Count, RhinoReason.Unreadable,
                                         (Name, Stored: stored, Current: Version, Migrations: Migrations.Count))
                                     from migrated in Migrations.Skip(Migrations.Count - needed).FoldM(root, static (current, step) => step(current)).As()
                                     from decoded in Codec.Decode(new Rasm.Data.EncodedBytes(
                                         Rasm.Data.CodecKind.Json,
                                         JsonSerializer.SerializeToUtf8Bytes(migrated, DictionaryCodec.Options)))
                                     select decoded
                                   : Fault.Of(RhinoReason.Unsupported, (Name, Stored: stored, Current: Version, Kind: raw.Kind)))
                           .Map<Rasm.Data.Envelope<T, OpaqueNode>>(static value => new Rasm.Data.Envelope<T, OpaqueNode>.Decoded(value)),
                   }
                   select result)
           select envelope;

    private Fin<Unit> Validated()
        => Fault.Unless(
            !string.IsNullOrWhiteSpace(Name) && MinimumVersion >= 0 && Version >= MinimumVersion,
            RhinoReason.Invalid,
            (Name, Version, MinimumVersion));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class LinkScope : IDisposable {
    private readonly Ref<Option<EventHandler<LinkTypeEventArgs>>> _handler;

    private LinkScope(EventHandler<LinkTypeEventArgs> handler) {
        _handler = Ref(Some(handler));
        GrasshopperIO.IO.LinkType += handler;
    }

    public static LinkScope Attach(Func<Guid, Option<Type>> resolve) {
        EventHandler<LinkTypeEventArgs> handler = (_, args) => {
            if (args.Type is null)
                resolve(args.Identifier).Iter(args.AssociateType);
        };
        return new(handler);
    }

    public static IO<Unit> Scoped(Func<Guid, Option<Type>> resolve)
        => Scopes.Acquired(IO.lift(() => Attach(resolve))).Map(unit);

    public static Fin<IoIdDiagnostic> CheckIoId(Type candidate)
        => GrasshopperIO.IO.TryGetIoId(candidate, out Guid id, inherit: false)
            ? new IoIdDiagnostic(id, candidate, Optional(GrasshopperIO.IO.ResolveType(id)))
            : Fault.Of(RhinoReason.Missing, candidate);

    public static Seq<IoIdDiagnostic> FindDuplicateIoIds(Seq<Type> candidates) {
        Seq<(Guid Id, Type Candidate)> identified = candidates
            .Choose(static candidate => GrasshopperIO.IO.TryGetIoId(candidate, out Guid id, inherit: false) ? Some((id, candidate)) : None)
            .Strict();
        return identified.Fold(
                (Seen: HashMap<Guid, Type>(), Conflicts: Seq<IoIdDiagnostic>()),
                static (state, item) => {
                    Option<Type> registered = Optional(GrasshopperIO.IO.ResolveType(item.Id));
                    Option<Type> prior = state.Seen.Find(item.Id);
                    Option<Type> conflict = registered.Filter(existing => existing != item.Candidate)
                        || prior.Filter(existing => existing != item.Candidate);
                    return (
                        state.Seen.TryAdd(item.Id, item.Candidate),
                        conflict.IsSome ? state.Conflicts.Add(new IoIdDiagnostic(item.Id, item.Candidate, conflict)) : state.Conflicts);
                })
            .Conflicts;
    }

    public void Dispose()
        => atomic(() => (Held: _handler.Value, Next: _handler.Swap(static _ => None)).Held)
            .Iter(static handler => GrasshopperIO.IO.LinkType -= handler);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StorableCodec {
    internal const string VersionItem = "Version";
    internal const string KindItem = "Kind";
    internal const string BytesItem = "Bytes";

    public static StorableCodec<T> Json<T>(
        string name,
        int version,
        int minimumVersion = 0,
        Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull
        => new(name, version, DictionaryCodec.Info<T>(), minimumVersion, migrations);
}

public static class ArchiveFiles {

    // --- [ARCHIVES]

    public static IO<Archive> Read(FilePath path, Option<Func<string, bool>> filter = default)
        => IO.lift(() => Try.lift(() => filter.Match(
                Some: predicate => Archive.Read(path.To(), predicate),
                None: () => Archive.Read(path.To()))).Run()
            .MapFail(error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>()
                ? Fault.Of(RhinoReason.Missing, path, inner: error)
                : Fault.Of(RhinoReason.Unreadable, path, inner: error)));

    public static IO<int> Write(Archive archive, FilePath path, Option<Compression> compression = default)
        => from folder in IO.lift(() => Directory.CreateDirectory(path.Folder.To()))
           let staged = path.Folder[NamePart.Create(Guid.NewGuid().ToString("N")), FileExtension.Create("." + Archive.FileExtension)]
           from written in IO.lift(() => Try.lift(() => {
                   compression.Iter(level => archive.Compression = level);
                   archive.Write(staged.To(), out int byteCount);
                   return byteCount;
               }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, path, inner: error)))
               .Bind(byteCount => FilePublication.Publish(staged, path).Map(_ => byteCount))
               .Ensuring(IO.lift(() => {
                   if (File.Exists(staged.To()))
                       File.Delete(staged.To());
               }))
           select written;

    public static IO<int> WriteWithSidecars(
        Document document,
        FilePath path,
        FileContents contents,
        Action<Archive> populate,
        Option<Compression> compression = default,
        BackupMethod backup = BackupMethod.Default,
        Option<string> stamp = default)
        => from folder in IO.lift(() => Directory.CreateDirectory(path.Folder.To()))
           let staged = path.Folder[NamePart.Create(Guid.NewGuid().ToString("N")), FileExtension.Create("." + Archive.FileExtension)]
           from written in (
               from saved in IO.lift(() => {
                   DocumentIO io = new(document, trackFiles: false, reportErrors: false);
                   compression.Iter(level => io.Compression = level);
                   return Fault.Unless(io.SaveCopy(staged.To(), contents, backup, stamp.ValueUnsafe()), RhinoReason.Unwritable, path);
               }).OnMainThread
               from archive in Read(staged)
               from populated in IO.lift(() => Try.lift(() => populate(archive)).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, path, inner: error)))
               from bytes in Write(archive, path, compression)
               select bytes).Ensuring(IO.lift(() => {
                   if (File.Exists(staged.To()))
                       File.Delete(staged.To());
               }))
           select written;

    // --- [ENTRIES]

    public static Fin<Unit> AddRoot(Archive archive, string entryPath, Node root)
        => Try.lift(() => { archive.AddRoot(entryPath, root); }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, entryPath, inner: error));

    public static Option<Node> GetRoot(Archive archive, string entryPath) => Optional(archive.GetRoot(entryPath));

    public static Fin<Unit> AddText(Archive archive, string entryPath, string text)
        => Try.lift(() => { archive.AddText(entryPath, text); }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, entryPath, inner: error));

    public static Option<string> GetText(Archive archive, string entryPath) => Optional(archive.GetText(entryPath));

    public static Fin<Unit> AddData(Archive archive, string entryPath, ReadOnlyMemory<byte> data)
        => Try.lift(() => { archive.AddData(entryPath, data.ToArray()); }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, entryPath, inner: error));

    public static Option<ReadOnlyMemory<byte>> GetData(Archive archive, string entryPath)
        => Optional(archive.GetData(entryPath)).Map(static bytes => (ReadOnlyMemory<byte>)bytes);

    public static Fin<Unit> Remove(Archive archive, string entryPath)
        => Try.lift(() => { archive.Remove(entryPath); }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, entryPath, inner: error));

    public static Seq<string> Paths(Archive archive) => toSeq(archive.Paths).Strict();

    public static Archive WithCompression(Archive archive, Compression compression) {
        archive.Compression = compression;
        return archive;
    }

    public static ArchiveMessages Messages(Archive archive)
        => new(toSeq(archive.Notes).Strict(), toSeq(archive.Warnings).Strict(), toSeq(archive.Errors).Strict());

    // --- [DIFFS]

    public static GrasshopperIO.DataBase.Differences Diff(
        Node a,
        Node b,
        EqualityLevel level = EqualityLevel.ItemData,
        Seq<NodeMatcher> matchers = default)
        => Node.FindDifferences(a, b, level, [.. matchers]);

    public static GrasshopperIO.DataBase.Differences DiffDocuments(Node a, Node b, EqualityLevel level = EqualityLevel.ItemData)
        => Node.FindDifferences(a, b, level, new DocumentIO.ObjectNodeMatcher());

    // --- [INSPECTION]

    public static Fin<PluginRequirements> ReadRequirements(Archive archive)
        => Try.lift(() => PluginRequirements.Read(archive)).Run().MapFail(error => Fault.Of(RhinoReason.Unreadable, PluginRequirements.ArchiveEntry, inner: error));

    public static Fin<Unit> WriteRequirements(Archive archive, PluginRequirements requirements)
        => Try.lift(() => { requirements.Write(archive); }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, PluginRequirements.ArchiveEntry, inner: error));

    public static IO<PluginRequirements> DocumentRequirements(Document document, bool selectedOnly = false)
        => IO.lift(() => PluginRequirements.FromDocument(document, selectedOnly)).OnMainThread;

    public static IO<PluginRequirements> FileRequirements(FilePath path)
        => IO.lift(() => PluginRequirements.FromFile(path.To()));

    public static IO<Seq<string>> FindScribbleTexts(FilePath path)
        => IO.lift(() => Try.lift(() => toSeq(DocumentIO.FindScribbleTexts(path.To())).Strict()).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, path, inner: error)));

    public static IO<Option<Bitmap>> TryHarvestViewportThumbnail(FilePath path)
        => IO.lift(() => Try.lift(() => Optional(DocumentIO.TryHarvestViewportThumbnail(path.To()))).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, path, inner: error)));

    public static IO<Option<Bitmap>> TryHarvestCanvasThumbnail(FilePath path)
        => IO.lift(() => Try.lift(() => Optional(DocumentIO.TryHarvestCanvasThumbnail(path.To()))).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, path, inner: error)));

    // --- [ASSETS]

    public static IO<Seq<EmbeddedAsset>> ExportToEmbeddedFiles(
        Archive archive,
        File3dm model,
        Option<Func<string, bool>> filter = default,
        Option<Rasm.Data.DigestKind> digestKind = default) {
        Rasm.Data.DigestKind kind = digestKind.IfNone(Rasm.Data.DigestKind.Xxh128);
        return Scopes.Acquired(
                IO.lift(CreateTempDirectory),
                static folder => IO.lift(() => {
                    if (Directory.Exists(folder))
                        Directory.Delete(folder, recursive: true);
                }))
            .Bind(staging => IO.lift(() =>
                from existing in Conversions.Rows(model.EmbeddedFiles)
                    .Traverse(file => ReadEmbeddedBytes(file, staging).Map(bytes => Rasm.Data.ContentDigest.Compute(kind, bytes)))
                    .As()
                let initial = toHashSet(existing)
                let candidates = toSeq(archive.Paths)
                    .Filter(entry => filter.ForAll(accept => accept(entry)))
                    .Choose(entry => ReadEntryBytes(archive, entry).Map(bytes => (Entry: entry, Bytes: bytes)))
                    .Strict()
                from transferred in candidates.FoldM(
                        (Seen: initial, Added: Seq<EmbeddedAsset>()),
                        (state, item) => {
                            Rasm.Data.ContentDigest digest = Rasm.Data.ContentDigest.Compute(kind, item.Bytes);
                            if (state.Seen.Contains(digest))
                                return Fin.Succ(state);

                            string leaf = Path.GetFileName(item.Entry.Replace('\\', '/'));
                            string fileName = string.IsNullOrWhiteSpace(leaf) ? $"{digest.Hex}.dat" : leaf;
                            string subdir = Path.Join(staging, Guid.NewGuid().ToString("N"));
                            string stagedPath = Path.Join(subdir, fileName);
                            return Try.lift(() => {
                                Directory.CreateDirectory(subdir);
                                File.WriteAllBytes(stagedPath, item.Bytes);
                                return model.EmbeddedFiles.Add(stagedPath);
                            }).Run()
                                .MapFail(error => Fault.Of(RhinoReason.Unwritable, item.Entry, inner: error))
                                .Bind(added => Fault.Unless(added, RhinoReason.Declined, item.Entry))
                                .Map(_ => (state.Seen.Add(digest), state.Added.Add(new EmbeddedAsset(item.Entry, digest, item.Bytes.Length))));
                        })
                    .As()
                select transferred.Added))
            .Bracket();
    }

    public static IO<Seq<EmbeddedAsset>> ImportFromEmbeddedFiles(
        File3dm model,
        Archive archive,
        string prefix = "Assets/",
        Option<Rasm.Data.DigestKind> digestKind = default) {
        Rasm.Data.DigestKind kind = digestKind.IfNone(Rasm.Data.DigestKind.Xxh128);
        return Scopes.Acquired(
                IO.lift(CreateTempDirectory),
                static folder => IO.lift(() => {
                    if (Directory.Exists(folder))
                        Directory.Delete(folder, recursive: true);
                }))
            .Bind(staging => IO.lift(() => {
                HashSet<Rasm.Data.ContentDigest> initial = toHashSet(toSeq(archive.Paths)
                    .Choose(entry => ReadEntryBytes(archive, entry))
                    .Map(bytes => Rasm.Data.ContentDigest.Compute(kind, bytes)));
                string trimmedPrefix = prefix.Trim('/');
                return Conversions.Rows(model.EmbeddedFiles).FoldM(
                        (Seen: initial, Added: Seq<EmbeddedAsset>()),
                        (state, file) => ReadEmbeddedBytes(file, staging).Bind(bytes => {
                            Rasm.Data.ContentDigest digest = Rasm.Data.ContentDigest.Compute(kind, bytes);
                            if (state.Seen.Contains(digest))
                                return Fin.Succ(state);

                            string leaf = Path.GetFileName(file.Filename.Replace('\\', '/'));
                            string safeLeaf = string.IsNullOrWhiteSpace(leaf) ? $"{digest.Hex}.dat" : leaf;
                            string extension = Path.GetExtension(safeLeaf).ToUpperInvariant();
                            bool isText = extension is ".TXT" or ".CSV" or ".CS" or ".VB" or ".PY" or ".XML" or ".YAML" or ".JSON";
                            bool isData = extension is ".DAT" or ".PNG" or ".JPG" or ".TIFF" or ".ZIP" or ".3DM" or ".PDF" or ".DLL";
                            string targetLeaf = isText || isData ? safeLeaf : $"{safeLeaf}.dat";
                            string entryPath = string.IsNullOrEmpty(trimmedPrefix) ? targetLeaf : $"{trimmedPrefix}/{targetLeaf}";
                            Fin<Unit> stored = isText
                                ? AddText(archive, entryPath, Encoding.UTF8.GetString(bytes))
                                : AddData(archive, entryPath, bytes);
                            return stored.Map(_ => (state.Seen.Add(digest), state.Added.Add(new EmbeddedAsset(entryPath, digest, bytes.Length))));
                        }))
                    .As()
                    .Map(static result => result.Added);
            }))
            .Bracket();
    }

    private static string CreateTempDirectory() {
        string directory = Path.Join(Path.GetTempPath(), "gh2-assets-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        return directory;
    }

    private static Option<byte[]> ReadEntryBytes(Archive archive, string entryPath)
        => Optional(archive.GetData(entryPath))
            || Optional(archive.GetText(entryPath)).Map(static text => Encoding.UTF8.GetBytes(text));

    private static Fin<byte[]> ReadEmbeddedBytes(File3dmEmbeddedFile file, string staging) {
        string tempFile = Path.Join(staging, Guid.NewGuid().ToString("N") + ".bin");
        return Try.lift(() => file.SaveToFile(tempFile)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, file.Filename, inner: error))
            .Bind(saved => Fault.Unless(saved, RhinoReason.Unreadable, file.Filename))
            .Bind(_ => Try.lift(() => File.ReadAllBytes(tempFile)).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unreadable, file.Filename, inner: error)));
    }
}
