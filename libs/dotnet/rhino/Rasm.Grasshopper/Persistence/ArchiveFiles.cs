using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using GrasshopperIO.DataBase;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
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

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class LinkScope : IDisposable {
    private EventHandler<GrasshopperIO.LinkTypeEventArgs>? _handler;

    private LinkScope(Func<Guid, Option<Type>> resolve) {
        _handler = (_, args) => (args.Type is null ? resolve(args.Identifier) : None).Iter(args.AssociateType);
        GrasshopperIO.IO.LinkType += _handler;
    }

    public static LinkScope Attach(Func<Guid, Option<Type>> resolve) => new(resolve);

    public static IO<Unit> Scoped(Func<Guid, Option<Type>> resolve)
        => Scopes.Acquired(IO.lift(() => Attach(resolve))).Map(unit);

    public static Fin<IoIdDiagnostic> CheckIoId(Type candidate)
        => GrasshopperIO.IO.TryGetIoId(candidate, out Guid id, inherit: false)
            ? new IoIdDiagnostic(id, candidate, Optional(GrasshopperIO.IO.ResolveType(id)))
            : Fault.Of(RhinoReason.Missing, candidate);

    public static Seq<IoIdDiagnostic> FindDuplicateIoIds(Seq<Type> candidates)
        => candidates.Choose(static type => CheckIoId(type).ToOption())
            .Fold((Seen: HashMap<Guid, Type>(), Conflicts: Seq<IoIdDiagnostic>()), static (state, item) => {
                IoIdDiagnostic row = item.IsConflict ? item : item with { Registered = state.Seen.Find(item.Id) };
                return (state.Seen.TryAdd(item.Id, item.Candidate), row.IsConflict ? state.Conflicts.Add(row) : state.Conflicts);
            }).Conflicts;

    public void Dispose() => GrasshopperIO.IO.LinkType -= Interlocked.Exchange(ref _handler, value: null);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ArchiveFiles {

    // --- [ARCHIVES]

    private static readonly FileExtension s_archiveExtension = FileExtension.Create("." + Archive.FileExtension);

    public static IO<Archive> Read(FilePath path, Option<Func<string, bool>> filter = default)
        => Inspect(path, file => Archive.Read(file, filter.IfNone(static _ => true)));

    public static IO<int> Write(Archive archive, FilePath path, Option<GrasshopperIO.DataBase.Compression> compression = default)
        => Staged(path.Folder, s_archiveExtension, staged => Publish(archive, staged, path, compression));

    private static IO<int> Publish(Archive archive, FilePath staged, FilePath path, Option<GrasshopperIO.DataBase.Compression> compression)
        => IO.lift(() => Try.lift(() => {
            archive.Compression = compression.IfNone(archive.Compression);
            archive.Write(staged.To(), out int byteCount);
            return byteCount;
        }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, path, inner: error)))
            .Bind(bytes => FilePublication.Publish(staged, path).Map(_ => bytes));

    public static IO<int> WriteWithSidecars(
        Document document,
        FilePath path,
        FileContents contents,
        Action<Archive> populate,
        Option<GrasshopperIO.DataBase.Compression> compression = default,
        BackupMethod backup = BackupMethod.Default,
        Option<string> stamp = default)
        => Staged(path.Folder, s_archiveExtension, staged =>
               from saved in IO.lift(() => {
                   DocumentIO io = new(document, trackFiles: false, reportErrors: false);
                   io.Compression = compression.IfNone(io.Compression);
                   return Fault.Unless(io.SaveCopy(staged.To(), contents, backup, stamp.ValueUnsafe()), RhinoReason.Unwritable, path);
               }).OnMainThread
               from archive in Read(staged)
               from populated in IO.lift(() => Change(path.To(), () => populate(archive)))
               from bytes in Publish(archive, staged, path, compression)
               select bytes);

    internal static IO<T> Staged<T>(FolderPath folder, FileExtension extension, Func<FilePath, IO<T>> body)
        => Scopes.Acquired(IO.lift(() => {
            _ = Directory.CreateDirectory(folder.To());
            return folder[NamePart.Create(Guid.NewGuid().ToString("N")), extension];
        }), static path => IO.lift(() => File.Delete(path.To())))
            .Bind(body).Bracket();

    // --- [ENTRIES]

    public static Fin<Unit> AddRoot(Archive archive, string entryPath, Node root) => Change(entryPath, () => archive.AddRoot(entryPath, root));

    public static Option<Node> GetRoot(Archive archive, string entryPath) => Optional(archive.GetRoot(entryPath));

    public static Fin<Unit> AddText(Archive archive, string entryPath, string text) => Change(entryPath, () => archive.AddText(entryPath, text));

    public static Option<string> GetText(Archive archive, string entryPath) => Optional(archive.GetText(entryPath));

    public static Fin<Unit> AddData(Archive archive, string entryPath, ReadOnlyMemory<byte> data) => Change(entryPath, () => archive.AddData(entryPath, data.ToArray()));

    public static Option<ReadOnlyMemory<byte>> GetData(Archive archive, string entryPath)
        => Optional(archive.GetData(entryPath)).Map(static bytes => (ReadOnlyMemory<byte>)bytes);

    public static Fin<Unit> Remove(Archive archive, string entryPath) => Change(entryPath, () => archive.Remove(entryPath));

    private static Fin<Unit> Change(string entry, Action write)
        => Try.lift(write).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, entry, inner: error));

    public static Seq<string> Paths(Archive archive) => toSeq(archive.Paths).Strict();

    public static Archive WithCompression(Archive archive, GrasshopperIO.DataBase.Compression compression) {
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
        => Change(PluginRequirements.ArchiveEntry, () => requirements.Write(archive));

    public static IO<PluginRequirements> DocumentRequirements(Document document, bool selectedOnly = false)
        => IO.lift(() => PluginRequirements.FromDocument(document, selectedOnly)).OnMainThread;

    public static IO<PluginRequirements> FileRequirements(FilePath path) => Inspect(path, PluginRequirements.FromFile);

    public static IO<Seq<string>> FindScribbleTexts(FilePath path) => Inspect(path, static file => toSeq(DocumentIO.FindScribbleTexts(file)).Strict());

    public static IO<Option<Bitmap>> TryHarvestViewportThumbnail(FilePath path) => Inspect(path, static file => Optional(DocumentIO.TryHarvestViewportThumbnail(file)));

    public static IO<Option<Bitmap>> TryHarvestCanvasThumbnail(FilePath path) => Inspect(path, static file => Optional(DocumentIO.TryHarvestCanvasThumbnail(file)));

    private static IO<T> Inspect<T>(FilePath path, Func<string, T> read)
        => IO.lift(() => Try.lift(() => read(path.To())).Run()
            .MapFail(error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>()
                ? Fault.Of(RhinoReason.Missing, path, inner: error) : Fault.Of(RhinoReason.Unreadable, path, inner: error)));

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
        string root = prefix.Trim(Archive.PathSeparator);
        return WithStaging(staging => Transfer(Conversions.Rows(model.EmbeddedFiles),
            toHashSet(toSeq(archive.Paths).Choose(entry => Optional(archive.GetData(entry))).Map(bytes => ContentDigest.Compute(kind, bytes))), kind,
            file => ReadEmbeddedBytes(file, staging.FullName),
            (file, digest, bytes) => {
                string leaf = AssetLeaf(file.Filename, digest);
                string Entry(string name) => root.Length is 0 ? name : $"{root}{Archive.PathSeparator}{name}";
                Fin<string> Add(string path) => Try.lift(() => archive.AddDataUnsafe(path, bytes)).Run().Map(_ => path);
                return Add(Entry(leaf)).BindFail(error => error.HasException<ArgumentException>()
                    ? Add(Entry($"{digest.Hex}.dat")) : error).MapFail(error => Fault.Of(RhinoReason.Unwritable, file.Filename, inner: error));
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
                ? state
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
