using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Grasshopper2.Components.Standard;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.SpecialObjects;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.PlugIns;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using SuperLinq;

namespace Rasm.Grasshopper.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ReferencedFile(Guid Object, string Recorded, Option<FilePath> Found);

public sealed record DefinitionSummary(PluginRequirements Requirements, Seq<(Guid Object, string Text)> Scribbles, Seq<ReferencedFile> Files) {
    private sealed record StoredObject(Guid Id, Guid Type, Node Blob, Node Content);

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

    private static Fin<DefinitionSummary> Summarised(FilePath path, FileContents contents)
        => ArchiveFiles.Loaded(path, entry => s_entries.Exists(row => contents.HasFlag(row.Part) && StringComparer.OrdinalIgnoreCase.Equals(row.Entry, entry))).Bind(Of);

    // --- [ARCHIVES]

    public static Fin<DefinitionSummary> Of(Archive archive)
        => Fault.Unless(!archive.HasErrors, RhinoReason.Unreadable, archive.Location, inner: Error.New(string.Join(Environment.NewLine, archive.Errors)))
            .Bind(_ => Try.lift(() => Described(archive)).Run().MapFail(error => Fault.Of(RhinoReason.Unreadable, archive.Location, inner: error)));

    private static DefinitionSummary Described(Archive archive) {
        Option<T> Entry<T>(FileContents part, Func<string, T?> read) where T : class
            => s_entries.Find(row => row.Part == part && archive.Paths.Contains(row.Entry, StringComparer.OrdinalIgnoreCase)).Bind(row => Optional(read(row.Entry)));

        Option<ReadOnlyMemory<byte>> Picture(FileContents part) => Entry(part, archive.GetData).Map(static bytes => (ReadOnlyMemory<byte>)bytes);

        Guid scribble = GrasshopperIO.IO.GetIoId(typeof(ScribbleObject));
        HashMap<Guid, Seq<string>> pathKeys = HashMap(
            (GrasshopperIO.IO.GetIoId(typeof(ImageSamplerObject)), Seq<string>(nameof(ImageSamplerObject.ImageUri))),
            (GrasshopperIO.IO.GetIoId(typeof(DataFromFile)), toSeq(Enum.GetNames<FileSlot>()).Map(static slot => $"Slot{slot}").Strict()));
        Option<FilePath> host = Conversions.Present(archive.Location).Bind(static location => FilePath.From(location).ToOption());
        Seq<StoredObject> objects = Entry(FileContents.Objects, archive.GetRoot).ToSeq().Bind(static root => toSeq(Stored(root))).Strict();
        return new DefinitionSummary(
            InstalledPlugins.Combined(Entry(FileContents.Plugins, archive.GetRoot).ToSeq()
                .Bind(static root => toSeq(new PluginRequirements(root).All)) + objects.Choose(Supplier)),
            objects.Filter(item => item.Type == scribble)
                .Choose(static item => CustomText(item.Content, ScribbleObject.TextKey).Map(text => (item.Id, text))).Strict(),
            objects.Bind(item => (toSeq(Recorded(item.Content))
                + pathKeys.Find(item.Type).IfNone([]).Choose(key => CustomText(item.Content, key)).Filter(static path => path is not "default")
                    .Map(static path => (Absolute: Some(path), Relative: Option<string>.None)))
                .Map(path => new ReferencedFile(item.Id, (path.Absolute || path.Relative).IfNone(""), References.Resolve(path.Absolute, path.Relative, host)))).Strict()) {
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
           where content is not null && content.HasItem("id") && content.HasItem("__ioid")
           from item in Stored(content).Prepend(new StoredObject(content.Guid128("id"), content.Guid128("__ioid"), blob, content))
           select item;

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
        => TryReadValue(owner: null, content.FindNode(nameof(IDocumentObject.CustomValues)), key, out object? held)
            ? Optional(held as string).Filter(static text => !string.IsNullOrWhiteSpace(text))
            : None;

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern bool TryReadValue(KeyedValues? owner, GrasshopperIO.IReader? reader, string key, out object? value);
}
