using Rasm.Editing;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Storage.Files;
using Rhino;
using SkiaSharp;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SavedDesign(string Text) {
    public Option<string> Folder { get; init; }
    public Option<Rasm.Imaging.Analysis.Appearance> Look { get; init; }
    public Option<string> Picture { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SavedDesigns {
    private const int PicturePixels = 256;
    private static readonly Atom<Option<FolderPath>> s_studio = Atom(Option<FolderPath>.None);

    internal static PresetLocation Mine { get; } = new PresetLocation.User();
    internal static PresetLocation Model { get; } = RenderSettingsSource.Stored;
    internal static Option<PresetLocation> Studio => s_studio.Value.Map<PresetLocation>(static folder => new PresetLocation.Shared(folder));

    internal static PresetLibrary<SavedDesign> Library { get; } = new(nameof(SavedDesigns), DictionaryCodec.Info<SavedDesign>(),
        new StateReading<Seq<PresetLocation>>(IO.lift(static () => Seq(Mine, Model) + Studio.ToSeq()), HostEvent.Of(s_studio).Signal().Feed),
        IO.lift(TimeProvider.System.GetCurrentInstant));

    internal static IO<Unit> Load
        => from folder in StudioFolder.Read
           from known in s_studio.SwapIO(_ => FolderPath.From(folder).ToOption())
           from followed in Library.Follow
           select unit;

    internal static string Source(Preset<SavedDesign> preset)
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

    internal static Fin<MaterialDesign> Read(Preset<SavedDesign> preset)
        => from saved in preset.Value
           from design in MaterialDesign.From(saved.Text)
           select (preset.Location.Bind(static location => location is PresetLocation.Shared { Folder: var folder } ? Some(folder.To()) : None) || saved.Folder)
               .Map(design.At).IfNone(design);

    internal static IO<Unit> Keep(RhinoDoc doc, MaterialDesign design, string name, (Option<Rasm.Imaging.Analysis.Appearance> Look, Option<string> Picture) kept, PresetLocation to)
        => from saved in to is PresetLocation.Shared { Folder: var folder } ? Gathered(design, name, folder)
               : IO.pure(new SavedDesign(design.To()) { Folder = design.Origin })
           from added in Library.Add(Some(doc), name, to, saved with { Look = kept.Look, Picture = kept.Picture }, Some($"Keep {name}"))
           select unit;

    private static IO<SavedDesign> Gathered(MaterialDesign design, string name, FolderPath folder)
        => from pictures in IO.lift(design.Images.Map(static image => image.Path).Filter(static path => path.Length > 0).Distinct().Map(static (path, index) => (Path: path, Index: index)).Traverse(row =>
               from source in FilePath.From(row.Path)
               from owner in NamePart.From(name.Trim())
               from file in NamePart.From(Path.GetFileName(row.Path))
               from target in folder.File([owner, NamePart.Ordinal(row.Index), file])
               select (Target: target, Source: source)).As())
           from copied in when(!pictures.IsEmpty, FilePublication.Together(
               pictures.Map(static row => (row.Target, (BlobSource)new BlobSource.File(row.Source))), FileWriteMode.Overwrite)).As()
           from moved in IO.lift(design.Relocated(folder.To(), path => pictures.Find(row => string.Equals(row.Source.To(), path, StringComparison.Ordinal))
               .Map(static row => row.Target.To()).IfNone(path)))
           select new SavedDesign(moved.To());

    // --- [PICTURES]

    internal static IO<string> Encoded(PixelFrame picture)
        => (from display in IO.lift(PictureRegion.Whole(picture.Size).Swatch(picture, PicturePixels).Bind(static small => small.Straight.Converted(ColorEncoding.Srgb)))
            from stream in use(static () => new MemoryStream())
            from written in new ImageFile.Jpeg(display, JpegCodec.Default).Write(FileMetadata.Empty, stream)
            select Convert.ToBase64String(stream.ToArray())).Bracket();

    internal static Fin<Rasm.Skia.Media.ImageSource> Decoded(string picture)
        => Try.lift(() => Optional(SKImage.FromEncodedData(Convert.FromBase64String(picture)))).Run()
            .Bind(static image => image.Map<Rasm.Skia.Media.ImageSource>(static held => new Rasm.Skia.Media.ImageSource.Still(held)).ToFin(Fault.Of(RhinoReason.Unreadable, nameof(SavedDesign.Picture))));
}
