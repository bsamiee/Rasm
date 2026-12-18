using System.Text.Json;
using System.Text.Json.Nodes;
using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using GrasshopperIO;
using GrasshopperIO.DataBase;
using Rasm.Data;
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

public sealed record EmbeddedAsset(string Path, ContentDigest Digest, int ByteCount);

public sealed record IoIdDiagnostic(Guid Id, Type Candidate, Option<Type> Registered) {
    public bool IsConflict => Registered.Exists(existing => existing != Candidate);
}

public sealed record OpaqueNode(string Name, ReadOnlyMemory<byte> Serialised) {
    public static Fin<OpaqueNode> Capture(Node node, Option<string> pathHint = default)
        => Try.lift(() => GrasshopperIO.IO.WriteNodeToByteArray(node, pathHint.AsEnumerable().FirstOrDefault())).Run()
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
            .Bind(_ => Try.lift(() => GrasshopperIO.IO.ReadNodeFromByteArray(Serialised.ToArray(), pathHint.AsEnumerable().FirstOrDefault())).Run()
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
                                     from migrated in StorableCodec.Migrate(Name, root, stored, Version, Migrations)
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
        EventHandler<LinkTypeEventArgs> handler = (_, args)
            => (args.Type is null ? resolve(args.Identifier) : None).Iter(args.AssociateType);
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

    internal static Fin<JsonNode> Migrate(string key, JsonNode node, int stored, int current, Seq<Func<JsonNode, Fin<JsonNode>>> migrations) {
        int needed = current - stored;
        return Fault.Unless(needed <= migrations.Count, RhinoReason.Unreadable, (key, Stored: stored, Current: current, Migrations: migrations.Count))
            .Bind(_ => migrations.Skip(migrations.Count - needed).FoldM(node, static (value, step) => step(value)).As());
    }
}

public static class ArchiveFiles {

    // --- [ARCHIVES]

    private static readonly FileExtension s_archiveExtension = FileExtension.Create("." + Archive.FileExtension);

    public static IO<Archive> Read(FilePath path, Option<Func<string, bool>> filter = default)
        => IO.lift(() => Try.lift(() => filter.Match(
                Some: predicate => Archive.Read(path.To(), predicate),
                None: () => Archive.Read(path.To()))).Run()
            .MapFail(error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>()
                ? Fault.Of(RhinoReason.Missing, path, inner: error)
                : Fault.Of(RhinoReason.Unreadable, path, inner: error)));

    public static IO<int> Write(Archive archive, FilePath path, Option<Compression> compression = default)
        => Staged(path.Folder, s_archiveExtension, staged =>
            IO.lift(() => Try.lift(() => {
                   archive.Compression = compression.IfNone(archive.Compression);
                   archive.Write(staged.To(), out int byteCount);
                   return byteCount;
               }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, path, inner: error)))
               .Bind(byteCount => FilePublication.Publish(staged, path).Map(_ => byteCount)));

    public static IO<int> WriteWithSidecars(
        Grasshopper2.Doc.Document document,
        FilePath path,
        FileContents contents,
        Action<Archive> populate,
        Option<Compression> compression = default,
        BackupMethod backup = BackupMethod.Default,
        Option<string> stamp = default)
        => Staged(path.Folder, s_archiveExtension, staged =>
               from saved in IO.lift(() => {
                   DocumentIO io = new(document, trackFiles: false, reportErrors: false);
                   io.Compression = compression.IfNone(io.Compression);
                   return Fault.Unless(io.SaveCopy(staged.To(), contents, backup, stamp.AsEnumerable().FirstOrDefault()), RhinoReason.Unwritable, path);
               }).OnMainThread
               from archive in Read(staged)
               from populated in IO.lift(() => Try.lift(() => populate(archive)).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, path, inner: error)))
               from bytes in Write(archive, path, compression)
               select bytes);

    internal static IO<T> Staged<T>(FolderPath folder, FileExtension extension, Func<FilePath, IO<T>> body)
        => Scopes.Acquired(IO.lift(() => {
                _ = Directory.CreateDirectory(folder.To());
                return folder[NamePart.Create(Guid.NewGuid().ToString("N")), extension];
            }), static path => IO.lift(() => File.Delete(path.To())))
            .Bind(body).Bracket();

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

    public static IO<PluginRequirements> DocumentRequirements(Grasshopper2.Doc.Document document, bool selectedOnly = false)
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
        Option<DigestKind> digestKind = default) {
        DigestKind kind = digestKind.IfNone(DigestKind.Xxh128);
        return WithStaging(staging =>
            from existing in Conversions.Rows(model.EmbeddedFiles)
                .Traverse(file => ReadEmbeddedBytes(file, staging.FullName).Map(bytes => ContentDigest.Compute(kind, bytes))).As()
            let candidates = toSeq(archive.Paths)
                .Filter(entry => filter.ForAll(accept => accept(entry)))
                .Choose(entry => Optional(archive.GetData(entry)).Map(bytes => (Entry: entry, Bytes: bytes)))
                .Strict()
            from transferred in Transfer(candidates, toHashSet(existing), kind, static item => item.Bytes,
                (item, digest, bytes) => {
                    string entry = item.Entry;
                    return Try.lift(() => {
                        DirectoryInfo holder = staging.CreateSubdirectory(Guid.NewGuid().ToString("N"));
                        string path = Path.Join(holder.FullName, AssetLeaf(entry, digest));
                        File.WriteAllBytes(path, bytes);
                        return model.EmbeddedFiles.Add(path);
                    }).Run()
                        .MapFail(error => Fault.Of(RhinoReason.Unwritable, entry, inner: error))
                        .Bind(added => Fault.Unless(added, RhinoReason.Declined, entry))
                        .Map(_ => entry);
                })
            select transferred);
    }

    public static IO<Seq<EmbeddedAsset>> ImportFromEmbeddedFiles(
        File3dm model,
        Archive archive,
        string prefix = "Assets/",
        Option<DigestKind> digestKind = default) {
        DigestKind kind = digestKind.IfNone(DigestKind.Xxh128);
        string root = prefix.Trim('/');
        return WithStaging(staging => Transfer(Conversions.Rows(model.EmbeddedFiles),
            toHashSet(toSeq(archive.Paths).Choose(entry => Optional(archive.GetData(entry))).Map(bytes => ContentDigest.Compute(kind, bytes))), kind,
            file => ReadEmbeddedBytes(file, staging.FullName),
            (file, digest, bytes) => {
                string leaf = AssetLeaf(file.Filename, digest);
                string target = Path.GetExtension(leaf).ToUpperInvariant() switch {
                    ".TXT" or ".CSV" or ".CS" or ".VB" or ".PY" or ".XML" or ".YAML" or ".JSON" or
                    ".DAT" or ".PNG" or ".JPG" or ".TIFF" or ".ZIP" or ".3DM" or ".PDF" or ".DLL" => leaf,
                    _ => $"{leaf}.dat",
                };
                string entry = string.Join('/', Seq(root, target).Filter(static part => part.Length > 0));
                return Try.lift(() => archive.AddDataUnsafe(entry, bytes)).Run()
                    .MapFail(error => Fault.Of(RhinoReason.Unwritable, entry, inner: error))
                    .Map(_ => entry);
            }));
    }

    private static IO<Seq<EmbeddedAsset>> WithStaging(Func<DirectoryInfo, Fin<Seq<EmbeddedAsset>>> body)
        => Scopes.Acquired(IO.lift(static () => Directory.CreateTempSubdirectory()),
                static directory => IO.lift(() => directory.Delete(recursive: true)))
            .Bind(directory => IO.lift(() => body(directory))).Bracket();

    private static Fin<Seq<EmbeddedAsset>> Transfer<T>(Seq<T> candidates, HashSet<ContentDigest> seen, DigestKind kind,
        Func<T, Fin<byte[]>> read, Func<T, ContentDigest, byte[], Fin<string>> write)
        => candidates.FoldM((Seen: seen, Added: Seq<EmbeddedAsset>()), (state, item) => read(item).Bind(bytes => {
            ContentDigest digest = ContentDigest.Compute(kind, bytes);
            return state.Seen.Contains(digest)
                ? Fin.Succ(state)
                : write(item, digest, bytes).Map(entry => (state.Seen.Add(digest), state.Added.Add(new EmbeddedAsset(entry, digest, bytes.Length))));
        })).As().Map(static result => result.Added);

    private static string AssetLeaf(string entry, ContentDigest digest)
        => Path.GetFileName(entry.Replace('\\', '/')) is var leaf && !string.IsNullOrWhiteSpace(leaf) && leaf is not "." and not ".." ? leaf : $"{digest.Hex}.dat";

    private static Fin<byte[]> ReadEmbeddedBytes(File3dmEmbeddedFile file, string staging) {
        string tempFile = Path.Join(staging, Guid.NewGuid().ToString("N") + ".bin");
        return Try.lift(() => file.SaveToFile(tempFile)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, file.Filename, inner: error))
            .Bind(saved => Fault.Unless(saved, RhinoReason.Unreadable, file.Filename))
            .Bind(_ => Try.lift(() => File.ReadAllBytes(tempFile)).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unreadable, file.Filename, inner: error)));
    }
}
