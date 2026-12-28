using System.Collections.Generic;
using Grasshopper2.Components.Standard;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.SpecialObjects;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.PlugIns;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Events;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rhino.FileIO;
using SuperLinq;

namespace Rasm.Grasshopper.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EmbeddedAsset(string Path, ContentDigest Digest, int ByteCount);

public sealed record ReferencedFile(Guid Object, string Recorded, Option<FilePath> Found);

public sealed record DefinitionSummary(PluginRequirements Requirements, Seq<(Guid Object, string Text)> Scribbles, Seq<ReferencedFile> Files) {
    private sealed record StoredObject(Guid Id, Guid Type, Node Blob, Node Content);

    private static readonly Guid s_scribble = GrasshopperIO.IO.GetIoId(typeof(ScribbleObject));
    private static readonly HashMap<Guid, Seq<string>> s_pathKeys = HashMap(
        (GrasshopperIO.IO.GetIoId(typeof(ImageSamplerObject)), Seq<string>(nameof(ImageSamplerObject.ImageUri))),
        (GrasshopperIO.IO.GetIoId(typeof(DataFromFile)), toSeq(Enum.GetNames<FileSlot>()).Map(static slot => $"Slot{slot}").Strict()));

    private static readonly Seq<(FileContents Part, string Entry)> s_entries = [
        (FileContents.None, "Notes.txt"),
        (FileContents.Canvas, "canvas.png"),
        (FileContents.Canvas, "canvas.jpg"),
        (FileContents.Viewport, "viewport.png"),
        (FileContents.Viewport, "viewport.jpg"),
        (FileContents.Plugins, PluginRequirements.ArchiveEntry),
        (FileContents.Objects, "Document.root"),
    ];

    public Option<string> Notes { get; init; }
    public Option<ReadOnlyMemory<byte>> Canvas { get; init; }
    public Option<ReadOnlyMemory<byte>> Viewport { get; init; }

    // --- [FILES]

    public static IO<DefinitionSummary> Read(FilePath path, FileContents contents = FileContents.All)
        => IO.liftAsync(environment => Task.Run(() => Summarised(path, contents), environment.Token)).Bind(static summary => IO.lift(summary));

    public static IO<Seq<(FilePath File, Fin<DefinitionSummary> Summary)>> List(
        FolderPath folder, FileContents contents = FileContents.All, SearchOption scope = SearchOption.TopDirectoryOnly)
        => folder.Files([FileExtension.Create(DocumentIO.G2ZipExtension)], scope).Bind(files => IO.liftAsync(environment => Task.Run(() => toSeq(files.AsParallel().AsOrdered()
            .WithCancellation(environment.Token).Select(file => (File: file, Summary: Summarised(file, contents))).ToArray()), environment.Token)));

    internal static Fin<DefinitionSummary> Summarised(FilePath path, FileContents contents)
        => ArchiveFiles.Loaded(path, entry => s_entries.Exists(row => contents.HasFlag(row.Part) && StringComparer.OrdinalIgnoreCase.Equals(row.Entry, entry))).Bind(Of);

    // --- [ARCHIVES]

    public static Fin<DefinitionSummary> Of(Archive archive)
        => Fault.Unless(!archive.HasErrors, RhinoReason.Unreadable, archive.Location, inner: Error.New(string.Join(Environment.NewLine, archive.Errors)))
            .Bind(_ => Try.lift(() => Described(archive)).Run().MapFail(error => Fault.Of(RhinoReason.Unreadable, archive.Location, inner: error)));

    private static DefinitionSummary Described(Archive archive) {
        FrozenSet<string> paths = archive.Paths.ToFrozenSet(StringComparer.OrdinalIgnoreCase);
        Option<T> Entry<T>(FileContents part, Func<string, T?> read) where T : class
            => s_entries.Find(row => row.Part == part && paths.Contains(row.Entry)).Bind(row => Optional(read(row.Entry)));

        Option<ReadOnlyMemory<byte>> Picture(FileContents part) => Entry(part, archive.GetData).Map(static bytes => (ReadOnlyMemory<byte>)bytes);

        Option<FilePath> host = Conversions.Present(archive.Location).Bind(static location => FilePath.From(location).ToOption());
        Seq<StoredObject> objects = Entry(FileContents.Objects, archive.GetRoot).ToSeq().Bind(static root => toSeq(Stored(root))).Strict();
        return new DefinitionSummary(
            InstalledPlugins.Combined(Entry(FileContents.Plugins, archive.GetRoot).ToSeq()
                .Bind(static root => toSeq(new PluginRequirements(root).All)) + objects.Choose(Supplier)),
            objects.Filter(static item => item.Type == s_scribble)
                .Choose(static item => CustomText(item.Content, ScribbleObject.TextKey).Map(text => (item.Id, text))).Strict(),
            objects.Bind(item => (toSeq(Recorded(item.Content))
                + s_pathKeys.Find(item.Type).IfNone([]).Choose(key => CustomText(item.Content, key)).Filter(static path => path is not "default")
                    .Map(static path => (Absolute: Some(path), Relative: Option<string>.None)))
                .Map(path => new ReferencedFile(item.Id, Conversions.Unset(path.Absolute || path.Relative), References.Resolve(path.Absolute, path.Relative, host)))).Strict()) {
            Notes = Entry(FileContents.None, archive.GetText),
            Canvas = Picture(FileContents.Canvas),
            Viewport = Picture(FileContents.Viewport),
        };
    }

    // --- [OBJECTS]

    private static IEnumerable<StoredObject> Stored(Node holder)
        => from list in new[] {
               holder.FindNode(nameof(Document.Objects)),
               holder.FindNode(nameof(Cluster.InnerDocument))?.FindNode(nameof(Document.Objects)),
               holder.FindNode(nameof(Chain)),
           }.OfType<Node>()
           from blob in list.Nodes
           let content = blob.FindNode("obj")
           where content?.HasItem("id") is true && content.HasItem("__ioid")
           from item in Stored(content).Prepend(new StoredObject(content.Guid128("id"), content.Guid128("__ioid"), blob, content))
           select item;

    internal static PluginRequirements Required(Node definition) => InstalledPlugins.Combined(toSeq(Stored(definition)).Choose(Supplier));

    private static Option<PluginRequirement> Supplier(StoredObject item)
        => Optional(item.Blob.FindItem("pId")).Map(id => new PluginRequirement(id.GetGuid, item.Blob.FindItem("pName")?.GetString, version: null, core: false, [item.Type]));

    // --- [REFERENCES]

    private static IEnumerable<(Option<string> Absolute, Option<string> Relative)> Recorded(Node content)
        => SuperEnumerable.TraverseDepthFirst(content, static node => node.Nodes.Where(static child => child.Name.Label is not (nameof(Cluster.InnerDocument) or nameof(Chain))))
            .SelectMany(static node => node.Items.SelectMany(static stored => stored.Value.RawData switch {
                GrasshopperIO.AbsRelPaths path => [path],
                GrasshopperIO.AbsRelPaths[] paths => paths,
                _ => Enumerable.Empty<GrasshopperIO.AbsRelPaths>(),
            }).Select(static path => (Absolute: Conversions.Present(path.Absolute?.ToString()), Relative: Conversions.Present(path.Relative?.ToString())))
                .Concat(Typed(node).Select(static text => (Absolute: Some(text), Relative: Option<string>.None))));

    private static IEnumerable<string> Typed(Node parameter)
        => parameter.FindItem(nameof(TextParameter.Flavour))?.RawData is (int)TextFlavour.OpenFile
            && parameter.FindNode(nameof(IParameter.Inputs))?.FindItem("Ids")?.GetGuidArray is null or []
            && parameter.FindNode(nameof(IParameter<>.PersistentData)) is { } stored
                ? Grasshopper2.Data.Garden.ReadITree(stored).NonNullItems.OfType<string>().Where(static text => !string.IsNullOrWhiteSpace(text))
                : [];

    private static Option<string> CustomText(Node content, string key)
        => (from values in Optional(content.FindNode(nameof(IDocumentObject.CustomValues)))
            from row in toSeq(values.Items).Find(item => item is { Name.Label: "Key", Value.RawData: string name } && string.Equals(name, key, StringComparison.Ordinal))
            from held in Optional(values.FindItem(new("Val", row.Name.Index))?.RawData as string)
            select held).Filter(static text => !string.IsNullOrWhiteSpace(text));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ArchiveFiles {

    // --- [ARCHIVES]

    extension(Archive) {
        public static IO<Archive> Load(FilePath path, Func<string, bool>? filter = null) => IO.lift(() => Loaded(path, filter));
    }

    extension(Archive archive) {
        public IO<Unit> Publish(FilePath path)
            => FilePublication.WritePath(path, staged => IO.lift(() => Try.lift(() => archive.Clone().Write(staged.To())).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unwritable, path, inner: error))));
    }

    internal static Fin<Archive> Loaded(FilePath path, Func<string, bool>? filter)
        => Try.lift(() => Archive.Read(path.To(), filter ?? (static _ => true))).Run()
            .MapFail(error => Fault.Of(
                error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>() ? RhinoReason.Missing : RhinoReason.Unreadable, path, inner: error));

    // --- [ASSETS]

    extension(Archive archive) {
        public IO<Seq<EmbeddedAsset>> ExportTo(File3dm model, Func<string, bool>? filter = null, DigestKind? digestKind = null) {
            DigestKind kind = digestKind ?? DigestKind.Xxh128;
            return Staged(staging =>
                from existing in Conversions.Rows(model.EmbeddedFiles)
                    .Traverse(file => ReadEmbeddedBytes(file, staging.FullName).Map(bytes => ContentDigest.Compute(kind, bytes))).As()
                let candidates = toSeq(archive.Paths)
                    .Filter(entry => filter?.Invoke(entry) is not false)
                    .Choose(entry => Optional(archive.GetData(entry)).Map(bytes => (Entry: entry, Bytes: bytes)))
                    .Strict()
                from transferred in Transfer(candidates, toHashSet(existing), kind, static item => item.Bytes,
                    (item, digest, bytes) => Try.lift(() => {
                        DirectoryInfo holder = staging.CreateSubdirectory(Guid.NewGuid().ToString("N"));
                        string path = Path.Join(holder.FullName, AssetLeaf(item.Entry, digest));
                        File.WriteAllBytes(path, bytes);
                        return model.EmbeddedFiles.Add(path);
                    }).Run()
                        .MapFail(error => Fault.Of(RhinoReason.Unwritable, item.Entry, inner: error))
                        .Bind(added => Fault.Unless(added, RhinoReason.Declined, item.Entry))
                        .Map(_ => item.Entry))
                select transferred);
        }

        public IO<Seq<EmbeddedAsset>> ImportFrom(File3dm model, string prefix = "Assets/", DigestKind? digestKind = null) {
            DigestKind kind = digestKind ?? DigestKind.Xxh128;
            string root = prefix.Trim(Archive.PathSeparator);
            return Staged(staging => Transfer(Conversions.Rows(model.EmbeddedFiles),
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
    }

    private static IO<Seq<EmbeddedAsset>> Staged(Func<DirectoryInfo, Fin<Seq<EmbeddedAsset>>> body)
        => Scopes.Acquired(IO.lift(static () => Directory.CreateTempSubdirectory()),
                static directory => IO.lift(() => directory.Delete(recursive: true)))
            .Bind(directory => IO.lift(() => body(directory))).Bracket();

    private static Fin<Seq<EmbeddedAsset>> Transfer<T>(Seq<T> candidates, LanguageExt.HashSet<ContentDigest> seen, DigestKind kind,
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

    // --- [STORED_TYPES]

    public static IO<Unit> Resolved(Func<Guid, Option<Type>> resolve)
        => HostEvent.Of<GrasshopperIO.LinkTypeEventArgs>(static handler => GrasshopperIO.IO.LinkType += handler, static handler => GrasshopperIO.IO.LinkType -= handler)
            .Subscribe(args => (args.Type is null ? resolve(args.Identifier) : None).Iter(args.AssociateType));

    public static Seq<(Guid Id, Type Registered, Type Refused)> Conflicts(params Seq<Type> candidates) {
        Seq<(Guid Id, Type Type)> stored = candidates.Choose(static type => GrasshopperIO.IO.TryGetIoId(type, out Guid id, inherit: false) ? Some((Id: id, Type: type)) : None).Strict();
        HashMap<Guid, Type> holders = stored.Fold(HashMap<Guid, Type>(), static (held, row) => held.TryAdd(row.Id, Optional(GrasshopperIO.IO.ResolveType(row.Id)).IfNone(row.Type)));
        return stored.Choose(row => holders.Find(row.Id).Filter(holder => holder != row.Type).Map(holder => (row.Id, Registered: holder, Refused: row.Type))).Strict();
    }
}
