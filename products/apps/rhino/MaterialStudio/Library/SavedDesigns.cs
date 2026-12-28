using System.Xml.Linq;
using Rasm.Editing;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Render;
using SkiaSharp;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SavedDesign(string Text) {
    public bool IsPhysical { get; init; }
    public Option<string> Folder { get; init; }
    public HashMap<string, string> Pictures { get; init; }
    public Option<PictureAppearance> Look { get; init; }
    public Option<string> Picture { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SavedDesigns {
    private const int PicturePixels = 256;
    private static readonly Atom<Option<FolderPath>> s_studio = Atom(Option<FolderPath>.None);

    internal static PresetLocation Mine { get; } = new PresetLocation.User();
    internal static PresetLocation Model { get; } = RenderSettingsSource.Stored;
    internal static Option<PresetLocation> Studio => s_studio.Value.Map<PresetLocation>(static folder => new PresetLocation.Shared(folder));

    internal static PresetLibrary<SavedDesign> Library { get; } = new(nameof(SavedDesigns), RhinoJson.Info<SavedDesign>(),
        new StateReading<Seq<PresetLocation>>(IO.lift(static () => Seq(Mine, Model) + Studio.ToSeq()), HostEvent.Of(s_studio).Signal().Feed),
        IO.lift(TimeProvider.System.GetCurrentInstant));

    internal static IO<Unit> Load
        => from folder in StudioFolder.Read
           from known in s_studio.SwapIO(_ => FolderPath.From(folder).ToOption())
           from followed in Library.Follow
           select unit;

    internal static string Source(PresetEntry<SavedDesign> preset)
        => preset.Location.Map(static location => location switch {
            PresetLocation.User => "Mine",
            PresetLocation.Document => "Mine, kept with this model",
            PresetLocation.Shared { Folder: var folder } => Path.GetFileName(folder.To()),
        }).IfNone("Mine");

    // --- [STUDIO_FOLDER]

    private static Preference<string> StudioFolder { get; } = Preference.Current("", Some<Key>(new Key.Named(nameof(StudioFolder))));

    internal static IO<Unit> Choose(RhinoDoc doc)
        => StockDialog.Folder("Studio Folder", doc).Bind(static folder => Share(Some(folder)));

    internal static IO<Unit> Share(Option<FolderPath> folder)
        => from written in StudioFolder.Write(Conversions.Unset(folder.Map(static held => held.To())))
           from known in s_studio.SwapIO(_ => folder)
           select unit;

    // --- [DESIGNS]

    internal static Fin<MaterialDesign> Read(PresetEntry<SavedDesign> preset)
        => from saved in preset.Value
           from design in MaterialDesign.From(saved.Text)
           select (Shared(preset).Map(static folder => folder.To()) || saved.Folder).Map(design.At).IfNone(design);

    private static Option<FolderPath> Shared(PresetEntry<SavedDesign> preset) => preset.Location.Bind(static location => location is PresetLocation.Shared { Folder: var folder } ? Some(folder) : None);

    internal static IO<(PhysicalMaterial Surface, uint Hash)> Opened(RhinoDoc doc, PresetEntry<SavedDesign> preset, SavedDesign saved)
        => (from text in IO.lift(() => Shared(preset).Map(folder => Placed(saved, folder)).IfNone(saved.Text))
            from content in Contents.Pending(Contents.Create(doc, new ContentSource.Xml(text)))
            from material in IO.lift(() => Conversions.Cast<RenderMaterial>(content, preset.Name))
            from surface in PhysicalMaterial.Read(material)
            select (Surface: surface, Hash: material.RenderHash)).Bracket().OnMainThread;

    internal static IO<Unit> Keep(RhinoDoc doc, MaterialAppearance appearance, string name, (Option<PictureAppearance> Look, Option<string> Picture) seen, PresetLocation to)
        => from saved in (appearance, to) switch {
            (MaterialFinish { Design: var design }, PresetLocation.Shared { Folder: var folder }) =>
                from moved in Gathered(design.Images.Map(static image => image.Path), name, folder)
                from placed in IO.lift(design.Relocated(folder.To(), path => moved.Find(path).Map(static file => file.To()).IfNone(path)))
                select new SavedDesign(placed.To()),
            (MaterialFinish { Design: var design }, _) => IO.pure(new SavedDesign(design.To()) { Folder = design.Origin }),
            (PhysicalMaterial surface, PresetLocation.Shared { Folder: var folder }) =>
                from stated in Stated(doc, surface)
                from moved in Gathered(surface.Textures.Choose(static map => map.File).Map(static file => file.To()), name, folder)
                select stated with {
                    Pictures = toHashMap(Words(XDocument.Parse(stated.Text)).Map(static word => word.Value).Distinct().Choose(path =>
                        FilePath.From(path).ToOption().Bind(file => moved.Find(file.To())).Bind(file => folder.RelativeKey(file).ToOption()).Map(key => (path, key)))),
                },
            (PhysicalMaterial surface, _) => Stated(doc, surface),
            (_, PresetLocation.Document or PresetLocation.User or PresetLocation.Shared) => IO.fail<SavedDesign>(Fault.Of(RhinoReason.Unsupported, name)),
        }
           from added in Library.Add(Some(doc), name, to, saved with { Look = seen.Look, Picture = seen.Picture }, Some($"Keep {name}"))
           select unit;

    private static IO<SavedDesign> Stated(RhinoDoc doc, PhysicalMaterial surface)
        => Contents.Pending(surface.Create(doc)).Map(static content => new SavedDesign(content.Xml) { IsPhysical = true }).Bracket().OnMainThread;

    private static Seq<XText> Words(XDocument content) => toSeq(content.DescendantNodes().OfType<XText>()).Strict();

    private static string Placed(SavedDesign saved, FolderPath folder) {
        XDocument content = XDocument.Parse(saved.Text);
        _ = Words(content).Iter(word => saved.Pictures.Find(word.Value).Bind(key => FolderPath.RelativeSegments(key).Bind(folder.File).ToOption()).Iter(file => word.Value = file.To()));
        return content.ToString(SaveOptions.DisableFormatting);
    }

    private static IO<HashMap<string, FilePath>> Gathered(Seq<string> images, string name, FolderPath folder)
        => from pictures in IO.lift(images.Filter(static path => path.Length > 0).Distinct().Map(static (path, index) => (Path: path, Index: index)).Traverse(row =>
               from source in FilePath.From(row.Path)
               from owner in NamePart.From(name.Trim())
               from file in NamePart.From(Path.GetFileName(row.Path))
               from target in folder.File([owner, NamePart.Ordinal(row.Index), file])
               select (Target: target, Source: source)).As())
           from copied in when(!pictures.IsEmpty, FilePublication.Together(
               pictures.Map(static row => (row.Target, (BlobSource)new BlobSource.File(row.Source))), FileWriteMode.Overwrite)).As()
           select toHashMap(pictures.Map(static row => (row.Source.To(), row.Target)));

    // --- [PICTURES]

    internal static IO<string> Encoded(PixelFrame picture)
        => (from display in IO.lift(PictureRegion.Whole(picture.Size).Swatch(picture, PicturePixels).Bind(static small => small.Straight.Converted(ColorEncoding.Srgb)))
            from stream in use(static () => new MemoryStream())
            from written in new PictureFile.Raster(display, ImageFormat.Jpeg, OutputDepth.UInt8).Write(FileMetadata.Empty, stream)
            select Convert.ToBase64String(stream.ToArray())).Bracket();

    internal static Fin<SKImage> Decoded(string picture)
        => Try.lift(() => Optional(SKImage.FromEncodedData(Convert.FromBase64String(picture)))).Run().Bind(static image => image.ToFin(Fault.Of(RhinoReason.Unreadable, nameof(SavedDesign.Picture))));
}
