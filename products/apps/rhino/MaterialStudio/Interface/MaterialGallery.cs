using System.Globalization;
using MaterialStudio.Viewport;
using Rasm.Imaging.Materials;
using Rasm.Metal.Materials;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rhino.Render;
using SkiaSharp;

namespace MaterialStudio.Interface;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MaterialGallery {
    private sealed record Variety(MaterialStage Stage, MaterialPreset Preset) {
        internal Key Key { get; } = new Key.Named(Preset.Name).Under(new Key.Named(Stage.Name));
        internal string Family { get; } = MaterialForm.Titled(Stage.Name);
        internal string Name { get; } = MaterialForm.Titled(Preset.Name);
        internal Fin<MaterialFinish> Read() => MaterialDesign.From(Stage, Preset).Map(static design => new MaterialFinish(design));

        internal Item<Variety> Item(DocumentUnits units) => new(Name) {
            Section = Family,
            Terms = [Family, $"{Family} {Name}", Stage.Name, Preset.Name, .. Preset.Source.ToSeq(), .. Preset.Names.Values.Select(MaterialForm.Titled)],
            Note = Conversions.Present(Stage.Width > 0f, units.Format(UnitsNet.Length.FromMeters(Stage.Width))),
            Picture = Some<ItemPicture>(new ItemPicture.Live(Key, size => IO.lift(Read).Bind(finish => Picture(finish.Design, size, material_view_flags.whole)))),
        };
    }

    private static readonly SKColorSpace s_linear = SKColorSpace.CreateSrgbLinear();
    private static readonly Seq<Variety> s_presets = toSeq(MaterialListing.Current.Stages)
        .Filter(static stage => stage.Role is material_role.substance)
        .Bind(static stage => toSeq(stage.Presets).Map(preset => new Variety(stage, preset))).Strict();

    internal static Arrangement.Gallery Tiles { get; } = new() {
        Tile = new Sizing.Fixed(new Metric.Controls(5f)), Spacing = new Metric.Points(6f), FillOdd = false,
    };

    internal static Group<MaterialCatalog> Presets { get; } = new(Row.Each<MaterialCatalog, Variety>("Surfaces", static _ => Some(s_presets)) with {
        Arrangement = Tiles,
        Ordered = false,
        Removable = false,
        Identity = Some<Func<Variety, Key>>(static variety => variety.Key),
        Face = static (catalog, variety) => variety.Item(catalog.Units),
        Hovered = Some<Func<MaterialCatalog, Option<Variety>, IO<Unit>>>(static (catalog, choice) => choice.Match(
            Some: variety => IO.lift(variety.Read).Bind(finish => catalog.Preview.Show(new PreviewRequest.Edited(new MaterialSample.Formed(finish), catalog.Targets))),
            None: () => catalog.Restore)),
        Activated = Some<Func<MaterialCatalog, Variety, IO<Unit>>>(static (catalog, variety) => IO.lift(variety.Read)
            .Bind(finish => catalog.Draft(new MaterialSample.Formed(finish), Some(variety.Name)))),
    });

    internal static Group<MaterialCatalog> Document { get; } = new(
        Row.Of(static (MaterialCatalog catalog) => catalog.Setup.SelectionOnly) with {
            Name = "On selection only",
            Shown = static catalog => !catalog.Used.IsEmpty && catalog.Used.Count < catalog.Entries.Count,
        },
        Row.Each<MaterialCatalog, MaterialEntry>("Document materials", static catalog => Some(catalog.Entries)) with {
            Arrangement = Tiles,
            Ordered = false,
            Removable = false,
            Holds = static (catalog, entry) => !catalog.Setup.SelectionOnly || catalog.Used.IsEmpty || catalog.Used.Contains(entry.Id),
            Identity = Some<Func<MaterialEntry, Key>>(static entry => entry.Key),
            Selected = Some<Field<MaterialCatalog>>(Row.Of<MaterialCatalog, Option<Key>>("Current material",
                static catalog => Some(catalog.Subject.Map(static entry => entry.Key)), static (catalog, key) => catalog.Choose(key))),
            Face = static (catalog, entry) => new Item<MaterialEntry>(entry.Name) {
                Section = catalog.Used.Contains(entry.Id) ? "On selection" : entry.Kind,
                Terms = [entry.Kind, entry.Tags, .. entry.Finish.Map(static finish => Terms(finish.Design)).IfNone([])],
                Note = entry.Finish.Map(finish => catalog.Units.Format(finish.Width)),
                Actions = [
                    Row.Run<MaterialEntry>("Apply to Selection", held => catalog.AssignNative(held.Id)) with { Shown = _ => !catalog.Targets.IsEmpty },
                    Row.Run<MaterialEntry>("Select Uses", held => Placement.SelectUses(catalog.Document, held)),
                    Row.Run<MaterialEntry>("Make PBR Copy", held => catalog.AsPhysical(held)) with { Shown = static held => !held.Editable },
                    Row.Run<MaterialEntry>("Show in Rhino Materials", held => Contents.ShowMaterials(catalog.Document, [held.Id])),
                ],
                Picture = Some<ItemPicture>(entry.Finish.Match(
                    Some: finish => Live(catalog, finish, material_view_flags.whole, entry.Hash),
                    None: () => Native(catalog, entry))),
            },
            Hovered = Some<Func<MaterialCatalog, Option<MaterialEntry>, IO<Unit>>>(static (catalog, choice) => choice.Match(
                Some: entry => catalog.Preview.Show(new PreviewRequest.Stored(entry, catalog.Targets)),
                None: () => catalog.Restore)),
            Activated = Some<Func<MaterialCatalog, MaterialEntry, IO<Unit>>>(static (catalog, entry) => catalog.Open(entry)),
            Renamed = Some<Func<MaterialCatalog, MaterialEntry, Edit<string>, IO<Unit>>>(static (catalog, entry, edit) => catalog.Rename(entry, edit)),
        });

    internal static Items<MaterialCatalog, MaterialSample> Surface { get; } = Row.Each<MaterialCatalog, MaterialSample>("Preview", static catalog => Some(catalog.Sample.ToSeq())) with {
        Arrangement = new Arrangement.Gallery { Tile = new Sizing.Share(Fraction.MaxValue) },
        Ordered = false,
        Removable = false,
        Identity = Some<Func<MaterialSample, Key>>(static _ => new Key.Named(nameof(Surface))),
        Face = static (catalog, sample) => sample switch {
            MaterialSample.Formed formed => new Item<MaterialSample>(catalog.Title) {
                Picture = Some<ItemPicture>(Live(catalog, formed.Finish, catalog.Setup.View, catalog.Subject.Map(static entry => entry.Hash))),
                Terms = Terms(formed.Finish.Design),
                Note = Some(catalog.Units.Format(formed.Finish.Width)),
            },
            MaterialSample.Physical physical => new Item<MaterialSample>(catalog.Title) {
                Picture = Some<ItemPicture>(catalog.Shared(physical).Map(entry => Native(catalog, entry)).IfNone(() =>
                    new ItemPicture.Live(physical.Material, size => Scopes.Acquired(physical.Material.Create(catalog.Document))
                        .Bind(content => Picture(content, size)).Bracket().OnMainThread))),
                Terms = physical.Material.Textures.Choose(static map => map.File.Map(static file => file.To())),
                Note = physical.Material.Textures.Count switch {
                    0 => "Rhino PBR",
                    1 => "Rhino PBR · 1 map",
                    var count => string.Create(CultureInfo.CurrentCulture, $"Rhino PBR · {count} maps"),
                },
            },
        },
    };

    private static ItemPicture.Live Native(MaterialCatalog catalog, MaterialEntry entry)
        => new((entry.Id, entry.Hash), size => MaterialEntry.Existing(catalog.Document, entry.Id).Bind(content => Picture(content, size)).OnMainThread);

    private static IO<ImageSource> Picture(RenderMaterial material, SKSizeI size)
        => new ContentPreview(new System.Drawing.Size(size.Width, size.Height), new PreviewQuality.Quick()).Image(material)
            .Bind(found => IO.lift(found.Map(static image => (ImageSource)image).ToFin(Fault.Of(RhinoReason.Missing, material.Name))));

    private static Seq<string> Terms(MaterialDesign design)
        => [.. design.Steps.Bind(static step => MaterialForm.Titled(step.Stage.Name).Cons(step.Base.Map(MaterialForm.Titled).ToSeq() + step.Name.ToSeq())),
            .. design.Images, .. design.Origin.ToSeq()];

    private static ItemPicture.Live Live(MaterialCatalog catalog, MaterialFinish finish, material_view_flags view, Option<uint> hash)
        => new((finish.Design, view, hash, catalog.Setup.Revision), size => MetalMaterial.Resolve(finish.Design, catalog.Document)
            .Bind(design => Picture(design, size, view)));

    private static IO<ImageSource> Picture(MaterialDesign design, SKSizeI size, material_view_flags view)
        => MaterialBake.InBackground(MaterialLibrary.Default.Bind(library => {
            int side = int.Max(size.Width, size.Height);
            return library.Pictured(design, side, static lease => MetalImages.Backed(lease, s_linear), MaterialLibrary.QuickSheet with {
                views = view,
                size = (float)design.Width.Meters,
                texels = (uint)side,
                cells = (uint)side,
            });
        }));
}
