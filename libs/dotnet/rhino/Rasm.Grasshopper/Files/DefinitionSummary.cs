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
using Rasm.Traversals;
using Rhino.FileIO;
using SuperLinq;

namespace Rasm.Grasshopper.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EmbeddedAsset(string Path, ContentDigest Digest, int ByteCount);
public sealed record ReferencedFile(Guid Object, string Recorded, Option<FilePath> Found);

public sealed record DefinitionSummary(PluginRequirements Requirements, Seq<(Guid Object, string Text)> Scribbles, Seq<ReferencedFile> Files) {
    private sealed record StoredObject(Guid Id, Guid Type, Node Blob, Node Content);

    private const string NotesEntry = "Notes.txt";
    private static readonly Guid s_scribble = GrasshopperIO.IO.GetIoId(typeof(ScribbleObject));

    private static readonly HashMap<Guid, Seq<string>> s_pathKeys = HashMap(
        (GrasshopperIO.IO.GetIoId(typeof(ImageSamplerObject)), Seq(nameof(ImageSamplerObject.ImageUri))),
        (GrasshopperIO.IO.GetIoId(typeof(DataFromFile)), toSeq(Enum.GetNames<FileSlot>()).Map(static slot => $"Slot{slot}").Strict()));

    private static readonly Seq<(FileContents Part, string Entry)> s_entries = [
        (FileContents.Canvas, "canvas.png"),
        (FileContents.Canvas, "canvas.jpg"),
        (FileContents.Viewport, "viewport.png"),
        (FileContents.Viewport, "viewport.jpg"),
        (FileContents.Plugins, PluginRequirements.ArchiveEntry),
        (FileContents.Objects | FileContents.SelectedObjects, ArchiveFiles.DocumentEntry),
    ];

    public Option<string> Notes { get; init; }
    public Option<ReadOnlyMemory<byte>> Canvas { get; init; }
    public Option<ReadOnlyMemory<byte>> Viewport { get; init; }

    // --- [FILES]

    public static IO<DefinitionSummary> Read(FilePath path, FileContents contents = FileContents.All)
        => ArchiveFiles.Read(() => Summarised(path, contents));

    public static IO<Seq<(FilePath File, Fin<DefinitionSummary> Summary)>> List(
        FolderPath folder, FileContents contents = FileContents.All, SearchOption scope = SearchOption.TopDirectoryOnly)
        => folder.Files([FileExtension.Create(DocumentIO.G2ZipExtension)], scope).Bind(files => IO.liftAsync(environment => Task.Run(() => toSeq(files.AsParallel().AsOrdered()
            .WithCancellation(environment.Token).Select(file => (File: file, Summary: Summarised(file, contents))).ToArray()), environment.Token)));

    private static Fin<DefinitionSummary> Summarised(FilePath path, FileContents contents)
        => ArchiveFiles.Loaded(path, entry => StringComparer.OrdinalIgnoreCase.Equals(entry, NotesEntry)
            || s_entries.Exists(row => (row.Part & contents) is not FileContents.None && StringComparer.OrdinalIgnoreCase.Equals(row.Entry, entry))).Bind(Of);

    internal static Fin<PluginRequirements> Required(FilePath path)
        => ArchiveFiles.Loaded(path, static entry => StringComparer.OrdinalIgnoreCase.Equals(entry, ArchiveFiles.DocumentEntry)
            || StringComparer.OrdinalIgnoreCase.Equals(entry, PluginRequirements.ArchiveEntry))
            .Bind(Required);

    internal static Fin<PluginRequirements> Required(Archive archive) => archive.Decode(Contents).Map(static content => content.Requirements);

    // --- [ARCHIVES]

    public static Fin<DefinitionSummary> Of(Archive archive) => archive.Decode(static source => {
        Option<ReadOnlyMemory<byte>> Picture(FileContents part)
            => s_entries.Filter(row => row.Part == part).Choose(row => Optional(source.GetData(row.Entry))).Head
                .Map(static bytes => (ReadOnlyMemory<byte>)bytes);

        Option<FilePath> host = Conversions.Present(source.Location).Bind(static location => FilePath.From(location).ToOption());
        (PluginRequirements requirements, Seq<StoredObject> objects) = Contents(source);
        return new DefinitionSummary(
            requirements,
            objects.Filter(static item => item.Type == s_scribble)
                .Choose(static item => CustomText(item.Content, ScribbleObject.TextKey).Map(text => (item.Id, text))).Strict(),
            objects.Bind(item => (toSeq(Recorded(item.Content))
                + s_pathKeys.Find(item.Type).IfNone([]).Choose(key => CustomText(item.Content, key)
                    .Filter(path => key is not nameof(ImageSamplerObject.ImageUri) || path is not "default"))
                    .Map(static path => (Absolute: Some(path), Relative: Option<string>.None)))
                .Map(path => new ReferencedFile(item.Id, Conversions.Unset(path.Absolute || path.Relative), References.Resolve(path.Absolute, path.Relative, host)))).Strict()) {
            Notes = Optional(source.GetText(NotesEntry)),
            Canvas = Picture(FileContents.Canvas),
            Viewport = Picture(FileContents.Viewport),
        };
    });

    // --- [OBJECTS]

    private static IEnumerable<StoredObject> Stored(Node definition) {
        static IEnumerable<StoredObject> Members(Node holder)
            => new[] { holder.FindNode(nameof(Document.Objects)), holder.FindNode(nameof(Cluster.InnerDocument))?.FindNode(nameof(Document.Objects)), holder.FindNode(nameof(Chain)) }
                .OfType<Node>().SelectMany(static list => list.Nodes).Select(static blob => DocumentIO.ObjectNodeMatcher.IsObjectNode(blob, out Guid id, out Guid type)
                    && blob.FindNode(ObjectList.IoObjectKey) is { } content ? new StoredObject(id, type, blob, content) : null).OfType<StoredObject>();

        return Members(definition).SelectMany(static item => SuperEnumerable.TraverseDepthFirst(item, static parent => Members(parent.Content)));
    }

    private static (PluginRequirements Requirements, Seq<StoredObject> Objects) Contents(Archive archive) {
        string[] entries = [.. archive.Paths];
        Node? Root(string entry) => entries.Contains(entry, StringComparer.OrdinalIgnoreCase) ? archive.GetRoot(entry) : null;

        Seq<StoredObject> objects = Root(ArchiveFiles.DocumentEntry) is { } definition ? toSeq(Stored(definition)).Strict() : [];
        return (Required(objects, Root(PluginRequirements.ArchiveEntry) is { } manifest ? new PluginRequirements(manifest).All : []), objects);
    }

    internal static PluginRequirements Required(Node definition) => Required(Stored(definition), []);

    private static PluginRequirements Required(IEnumerable<StoredObject> objects, IEnumerable<PluginRequirement> recorded)
        => InstalledPlugins.Combined(recorded.Concat(
            from item in objects
            from supplier in Optional(item.Blob.FindItem(ObjectList.IoPluginIdKey)).Bind(static value => Conversions.Present(value.GetGuid)).ToSeq()
            group item by supplier into plugin
            select new PluginRequirement(plugin.Key, plugin.First().Blob.FindItem(ObjectList.IoPluginNameKey)?.GetString,
                version: null, core: false, [.. plugin.Select(static item => item.Type)])));

    // --- [REFERENCES]

    private static IEnumerable<(Option<string> Absolute, Option<string> Relative)> Recorded(Node content)
        => SuperEnumerable.TraverseDepthFirst(content, static node => node.Nodes.Where(static child => child.Name.Label is not (nameof(Cluster.InnerDocument) or nameof(Chain))
            && !DocumentIO.ObjectNodeMatcher.IsObjectNode(child, out _, out _)))
            .SelectMany(static node => node.Items.SelectMany(static stored => stored.Value.RawData switch {
                GrasshopperIO.AbsRelPaths path => [path],
                GrasshopperIO.AbsRelPaths[] paths => paths,
                _ => Enumerable.Empty<GrasshopperIO.AbsRelPaths>(),
            }).Select(static path => (Absolute: Conversions.Present(path.Absolute?.ToString()), Relative: Conversions.Present(path.Relative?.ToString())))
                .Concat(Typed(node).Select(static text => (Absolute: Some(text), Relative: Option<string>.None))));

    private static IEnumerable<string> Typed(Node parameter)
        => parameter.FindItem(nameof(TextParameter.Flavour))?.RawData is (int)TextFlavour.OpenFile
            && parameter.FindNode(nameof(IParameter.Inputs))?.FindItem("Ids")?.RawData is null or Guid[] { Length: 0 }
            && parameter.FindNode(nameof(IParameter<>.PersistentData)) is { } stored
                ? Grasshopper2.Data.Garden.ReadTree<string>(stored).NonNullItems.Where(static text => !string.IsNullOrWhiteSpace(text))
                : [];

    private static Option<string> CustomText(Node content, string key)
        => (from values in Optional(content.FindNode(nameof(IDocumentObject.CustomValues)))
            from row in toSeq(values.Items).Find(item => item is { Name.Label: "Key", Value.RawData: string name } && string.Equals(name, key, StringComparison.Ordinal))
            from held in Optional(values.FindItem(new("Val", row.Name.Index))?.RawData as string)
            select held).Filter(static text => !string.IsNullOrWhiteSpace(text));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ArchiveFiles {
    internal const string DocumentEntry = $"{nameof(Document)}.root";

    // --- [ARCHIVES]

    internal static IO<T> Read<T>(Func<Fin<T>> read)
        => IO.liftAsync(environment => Task.Run(read, environment.Token)).Bind(static result => IO.lift(result));

    extension(GrasshopperIO.DataBase.Difference difference) {
        public Seq<Guid> ObjectPath {
            get {
                Node node = difference.ChunkA ?? difference.ChunkB;
                return toSeq(node.FindParents(static name => name.IsIndexed).Prepend(node)).Choose(static parent =>
                    DocumentIO.ObjectNodeMatcher.IsObjectNode(parent, out Guid id, out _) ? Some(id) : None).Rev().Strict();
            }
        }
    }

    extension(Archive) {
        public static IO<Archive> Load(FilePath path, Func<string, bool>? filter = null) => Read(() => Loaded(path, filter));
    }

    extension(Archive archive) {
        internal Fin<T> Decode<T>(Func<Archive, T> read)
            => archive.HasErrors
                ? Fault.Of(RhinoReason.Unreadable, archive.Location, inner: Error.New(string.Join(Environment.NewLine, archive.Errors)))
                : Try.lift(() => read(archive)).Run().MapFail(error => Fault.Contextualize(error, RhinoReason.Unreadable, archive.Location));

        public IO<Unit> Publish(FilePath path)
            => FilePublication.WritePath(path, staged => IO.lift(() => Try.lift(() => archive.Clone().Write(staged.To())).Run()
                .MapFail(error => Fault.Contextualize(error, RhinoReason.Unwritable, path))).OffUi);
    }

    internal static Fin<Archive> Loaded(FilePath path, Func<string, bool>? filter)
        => Try.lift(() => Archive.Read(path.To(), filter ?? (static _ => true))).Run()
            .MapFail(error => Fault.Contextualize(error,
                error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>() ? RhinoReason.Missing : RhinoReason.Unreadable, path));

    // --- [ASSETS]

    extension(Archive archive) {
        public IO<Seq<EmbeddedAsset>> ExportTo(File3dm model, Func<string, bool>? filter = null, DigestKind? digestKind = null) {
            DigestKind kind = digestKind ?? DigestKind.Xxh128;
            return (from files in IO.lift(() => Conversions.Rows(model.EmbeddedFiles))
                    from existing in files.MapM(file => Embedded(file, (_, path) =>
                        IO.lift(() => File.OpenRead(path)).Using(stream => ContentDigest.Compute(kind, stream))))
                    let candidates = archive.Paths.Where(entry => filter?.Invoke(entry) is not false).Select(entry => IO.pure((Entry: entry, Bytes: archive[entry])))
                    from transferred in Transfer(candidates, toHashSet(existing), kind,
                        (entry, digest, bytes) => new BlobSource.PathWriter(path =>
                                IO.liftAsync(env => File.WriteAllBytesAsync(path, bytes, env.Token).ToUnit()))
                            .Use(path => IO.lift(() => Fault.Unless(model.EmbeddedFiles.Add(path), RhinoReason.Declined, entry)), Some(AssetLeaf(entry, digest)))
                            .MapFail(error => error.IsCancellation ? error : Fault.Wrap(error, RhinoReason.Unwritable, entry)).Map(_ => entry))
                    select transferred).OffUi;
        }

        public IO<Seq<EmbeddedAsset>> ImportFrom(File3dm model, string prefix = "Assets/", DigestKind? digestKind = null) {
            DigestKind kind = digestKind ?? DigestKind.Xxh128;
            string root = prefix.Trim(Archive.PathSeparator);
            return IO.lift(() => toHashSet(archive.Paths.Select(entry => ContentDigest.Compute(kind, archive[entry])))).Bind(existing =>
                Transfer(Conversions.Rows(model.EmbeddedFiles).Map(static file =>
                        Embedded(file, static (entry, path) => IO.liftAsync(env => File.ReadAllBytesAsync(path, env.Token)).Map(bytes => (Entry: entry, Bytes: bytes)))),
                    existing, kind, (entry, digest, bytes) => IO.lift(() => {
                        Fin<string> Add(string name) {
                            string path = root.Length is 0 ? name : $"{root}{Archive.PathSeparator}{name}";
                            return Try.lift(() => archive.AddDataUnsafe(path, bytes)).Run().Map(_ => path);
                        }

                        return Add(AssetLeaf(entry, digest)).BindFail(error => error.HasException<ArgumentException>()
                            ? Add($"{digest.Hex}.dat") : error).MapFail(error => Fault.Contextualize(error, RhinoReason.Unwritable, entry));
                    }))).OffUi;
        }
    }

    private static IO<T> Embedded<T>(File3dmEmbeddedFile file, Func<string, FilePath, IO<T>> read) {
        string entry = file.Filename;
        return new BlobSource.PathWriter(path => IO.lift(() => {
            using (file)
                return Fault.Unless(file.SaveToFile(path), RhinoReason.Unreadable, entry);
        })) { Output = PathOutput.RelativeToFolder }.Use(path => read(entry, path))
            .MapFail(error => error.IsCancellation ? error : Fault.Wrap(error, RhinoReason.Unreadable, entry));
    }

    private static IO<Seq<EmbeddedAsset>> Transfer(IEnumerable<IO<(string Entry, byte[] Bytes)>> candidates, LanguageExt.HashSet<ContentDigest> seen,
        DigestKind kind, Func<string, ContentDigest, byte[], IO<string>> write)
        => candidates.FoldM((Seen: seen, Added: Seq<EmbeddedAsset>()), (state, read) => read.Bind(item => {
            ContentDigest digest = ContentDigest.Compute(kind, item.Bytes);
            return state.Seen.Contains(digest)
                ? IO.pure(state)
                : write(item.Entry, digest, item.Bytes).Map(entry => (Seen: state.Seen.Add(digest), Added: state.Added.Add(new EmbeddedAsset(entry, digest, item.Bytes.Length))));
        })).Map(static result => result.Added);

    private static string AssetLeaf(string entry, ContentDigest digest)
        => Path.GetFileName(entry.Replace('\\', '/')) is var leaf && !string.IsNullOrWhiteSpace(leaf) && leaf is not "." and not ".." ? leaf : $"{digest.Hex}.dat";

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
