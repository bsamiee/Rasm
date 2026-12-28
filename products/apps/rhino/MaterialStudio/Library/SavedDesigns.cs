using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Materials.Metal;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Storage.Files;
using Rhino;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SavedDesign(string Text) {
    public Option<string> Folder { get; init; }
    public Option<Rasm.Imaging.Analysis.Appearance> Look { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SavedDesigns {
    private static readonly Atom<Option<FolderPath>> s_studio = Atom(Option<FolderPath>.None);

    internal static PresetLocation<SavedDesign> Mine { get; } = new PresetLocation<SavedDesign>.User();
    internal static PresetLocation<SavedDesign> Model { get; } = new PresetLocation<SavedDesign>.Document(RenderSettingsSource.Stored);
    internal static Option<PresetLocation<SavedDesign>> Studio => s_studio.Value.Map<PresetLocation<SavedDesign>>(static folder => new PresetLocation<SavedDesign>.Shared(folder));

    internal static PresetLibrary<SavedDesign> Library { get; } = new(nameof(SavedDesigns), DictionaryCodec.Info<SavedDesign>(),
        new StateReading<Seq<PresetLocation<SavedDesign>>>(IO.lift(static () => Seq(Mine, Model) + Studio.ToSeq()), HostEvent.Of(s_studio).Signal().Feed),
        IO.lift(TimeProvider.System.GetCurrentInstant));

    internal static IO<Unit> Load
        => from folder in StudioFolder.Read
           from known in s_studio.SwapIO(_ => FolderPath.From(folder).ToOption())
           from followed in Library.Follow
           select unit;

    internal static string Source(Preset<SavedDesign> preset)
        => preset.Location.Map(static location => location switch {
            PresetLocation<SavedDesign>.Stock => "Library",
            PresetLocation<SavedDesign>.User => "Mine",
            PresetLocation<SavedDesign>.Document => "Mine, kept with this model",
            PresetLocation<SavedDesign>.Shared { Folder: var folder } => Path.GetFileName(folder.To()),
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
           select (preset.Location.Bind(static location => location is PresetLocation<SavedDesign>.Shared { Folder: var folder } ? Some(folder.To()) : None) || saved.Folder)
               .Map(design.At).IfNone(design);

    internal static IO<Unit> Keep(RhinoDoc doc, MaterialDesign design, string name, Rasm.Imaging.Analysis.Appearance look, PresetLocation<SavedDesign> to)
        => from named in IO.lift(PresetName.Validated(name))
           from saved in to is PresetLocation<SavedDesign>.Shared { Folder: var folder } ? Gathered(design, named, folder)
               : IO.pure(new SavedDesign(design.To()) { Folder = design.Origin })
           from added in Library.Add(Some(doc), named, to, saved with { Look = Some(look) }, Some($"Keep {name}"))
           select unit;

    private static IO<SavedDesign> Gathered(MaterialDesign design, PresetName name, FolderPath folder)
        => from pictures in IO.lift(design.ImageBindings.Map(static image => image.Path).Distinct().Map(static (path, index) => (Path: path, Index: index)).Traverse(row =>
               from source in FilePath.From(row.Path)
               from owner in NamePart.From((string)name)
               from file in NamePart.From(Path.GetFileName(row.Path))
               from target in folder.File([owner, NamePart.Ordinal(row.Index), file])
               select (Target: target, Source: source)).As())
           from copied in when(!pictures.IsEmpty, FilePublication.Together(
               pictures.Map(static row => (row.Target, (BlobSource)new BlobSource.File(row.Source))), FileWriteMode.Overwrite)).As()
           from moved in IO.lift(design.Relocated(folder.To(), path => pictures.Find(row => string.Equals(row.Source.To(), path, StringComparison.Ordinal))
               .Map(static row => row.Target.To()).IfNone(path)))
           select new SavedDesign(moved.To());
}
