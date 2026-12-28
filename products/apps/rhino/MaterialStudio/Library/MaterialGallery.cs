using System.Globalization;
using MaterialStudio.Interface;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Materials;
using Rasm.Materials.Metal;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rhino.Render;
using SkiaSharp;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Variety(MaterialStage Stage, MaterialPreset Preset) {
    internal static Seq<Variety> All { get; } = toSeq(MaterialListing.Current.Stages).Filter(static stage => stage.Role is material_role.substance)
        .Bind(static stage => toSeq(stage.Presets).Map(preset => new Variety(stage, preset))).Strict();

    private static readonly FrozenDictionary<string, string> s_controls = toSeq(MaterialListing.Current.Stages).ToFrozenDictionary(
        static stage => stage.Name, static stage => string.Join(' ', stage.Parameters.Select(static parameter => MaterialForm.Titled(parameter.Path.Replace('.', '_'))).Distinct()),
        StringComparer.Ordinal);

    internal Key Key { get; } = new Key.Named(Preset.Name).Under(new Key.Named(Stage.Name));
    internal string Name { get; } = MaterialForm.Titled(Preset.Name);

    internal Seq<string> Terms => [Stage.Name, $"{Stage.Name} {Name}", s_controls[Stage.Name], .. Preset.Source.ToSeq(), .. Preset.Names.Values.Select(MaterialForm.Titled)];

    internal Fin<MaterialFinish> Read() => MaterialDesign.From(Stage, Preset).Map(static design => new MaterialFinish(design));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MaterialGallery {
    private static readonly SKColorSpace s_linear = SKColorSpace.CreateSrgbLinear();

    internal static Arrangement.Gallery Tiles { get; } = new() {
        Tile = new Sizing.Fixed(new StyleLength { Controls = 3f }), Spacing = new StyleLength(6f), FillOdd = false,
    };

    private static readonly Group<StudioState> s_width = new(
        Row.Of(Property.Of(static (StudioState state) => state.Bench.TileWidth).Mapped(static width => width.Meters.ToDouble(),
            static meters => UnitsNet.Length.FromMeters(Quantities.Exact(meters))) with {
            Domain = static _ => new Domain<double>.Measured(Scale.Length.Above(double.Epsilon) with { Usual = Some((0.1d, 10d)) }),
        }) with {
            Name = "Every tile shows",
            Help = "The same real width in every tile, so sizes compare.",
            Presets = [("0.3 m", 0.3d), ("1 m", 1d), ("3 m", 3d)],
        });

    private static readonly Group<StudioState> s_controls = new() {
        Name = "Change in this material",
        Content = static (_, query) => query.Value.Exists(static text => !string.IsNullOrWhiteSpace(text))
            ? Seq<Row<StudioState>>(MaterialForm.Steps.Under(StudioTools.Finish).Under(StudioTools.Finished))
            : [],
        Shown = static state => state.Finish.IsSome,
    };

    private static readonly Group<StudioState> s_model = new(
        Row.Of(static (StudioState state) => state.Bench.SelectionOnly) with {
            Name = "On the selection only",
            Shown = static state => !state.Wearing.IsEmpty && state.Wearing.Count < state.Materials.Count,
        },
        Row.Each<StudioState, MaterialEntry>("In this model", static state => Some(state.Materials)).Styled(arrangement: Tiles) with {
            Ordered = false,
            Removable = false,
            Holds = static (state, entry) => !state.Bench.SelectionOnly || state.Wearing.IsEmpty || state.Wearing.Contains(entry.Id),
            Identity = Some<Func<MaterialEntry, Key>>(static entry => entry.Key),
            Selected = Some<Field<StudioState>>(Row.Of<StudioState, Option<Key>>("Material in hand",
                static state => Some(state.Stored.Map(static entry => entry.Key)), Chosen)),
            Face = static (state, entry) => new Item<MaterialEntry>(entry.Name) {
                Section = "In this model",
                Terms = [entry.Kind, entry.Tags, .. entry.Finish.Map(static finish => Terms(finish.Design)).IfNone([])],
                Note = entry.Finish.Map(finish => state.Units.Format(finish.Width)),
                Actions = [
                    Row.Run<MaterialEntry>("Apply", held => Applied(state, new Candidate(Some(held), None, Some(held.Name)))) with { Shown = _ => !state.Selected.IsEmpty },
                    Row.Run<MaterialEntry>("Compare with This", held => state.Bring(bench => bench with { Rival = new Subject.Stored(held.Id) })),
                    Row.Run<MaterialEntry>("Select Its Uses", held => new MaterialTarget.Uses(held.Id).Select(state.Document).Map(static _ => unit)),
                    Row.Run<MaterialEntry>("Show in Rhino Materials", held => Contents.ShowMaterials(state.Document, [held.Id])),
                ],
            }.Styled(picture: Some<ItemPicture>(entry.Finish.Match(
                Some: finish => Picture(state, finish.Design, Some(entry.Hash)),
                None: () => new ItemPicture.Live((entry.Id, entry.Hash), size => entry.Content(state.Document).Bind(content => Thumbnail(content, size)).OnMainThread)))),
            Hovered = Some<Func<StudioState, Option<MaterialEntry>, IO<Unit>>>(static (state, choice) =>
                state.Try(choice.Map<Subject>(static entry => new Subject.Stored(entry.Id)))),
            Activated = Some<Func<StudioState, MaterialEntry, IO<Unit>>>(static (state, entry) => StudioState.Open(state.Document, entry.Id)),
            Renamed = Some<Func<StudioState, MaterialEntry, Edit<string>, IO<Unit>>>(static (state, entry, edit) => when(edit.Phase == EditPhase.Commit,
                entry.Content(state.Document).Bind(content => IO.lift(edit.From(Some(content.Name))).Bind(name => StudioState.Renamed(content, name)))).As()),
        });

    private static readonly Group<StudioState> s_library = new(Row.Each<StudioState, Variety>("Library", static _ => Some(Variety.All)).Styled(arrangement: Tiles) with {
        Ordered = false,
        Removable = false,
        Identity = Some<Func<Variety, Key>>(static variety => variety.Key),
        Face = static (state, variety) => new Item<Variety>(variety.Name) {
            Section = variety.Stage.Name,
            Terms = variety.Terms,
            Note = Conversions.Present(variety.Stage.Width > 0f, state.Units.Format(UnitsNet.Length.FromMeters(variety.Stage.Width))),
            Actions = [
                Row.Run<Variety>("Apply", held => held.Read().Bind(finish => Applied(state, new Candidate(None, Some<MaterialAppearance>(finish), Some(held.Name))))) with {
                    Shown = _ => !state.Selected.IsEmpty,
                },
                Row.Run<Variety>("Compare with This", held => IO.lift(held.Read).Bind(finish => IO.lift(Guid.NewGuid).Bind(id =>
                    state.Bring(bench => bench with { Rival = new Subject.Draft(id, finish, Some(held.Name)) })))),
            ],
        }.Styled(picture: Some<ItemPicture>(new ItemPicture.Live((variety.Key, state.Bench.TileWidth), size => IO.lift(variety.Read)
            .Bind(finish => Drawn(finish.Design, size, state.Bench.TileWidth))))),
        Hovered = Some<Func<StudioState, Option<Variety>, IO<Unit>>>(static (state, choice) => choice
            .Traverse(static variety => IO.lift(variety.Read).Bind(finish => IO.lift(Guid.NewGuid).Map<Subject>(id => new Subject.Draft(id, finish, Some(variety.Name)))))
            .As().Bind(state.Try)),
        Activated = Some<Func<StudioState, Variety, IO<Unit>>>(static (state, variety) => IO.lift(variety.Read)
            .Bind(finish => StudioState.Draft(state.Document, finish, Some(variety.Name)))),
    });

    internal static Seq<Group<StudioState>> Groups { get; } = [s_controls, s_width, s_model, s_library];

    // --- [CHOICES]

    private static Fin<StudioState> Chosen(StudioState state, Option<Key> key)
        => key.Traverse(id => state.Materials.Find(entry => entry.Key == id).ToFin(Fault.Of(RhinoReason.Missing, id))).As()
            .Map(entry => state with { Bench = state.Bench.With(entry.Map<Subject>(static held => new Subject.Stored(held.Id)).IfNone(new Subject.Selection())) });

    private static Fin<IO<Unit>> Applied(StudioState state, Candidate candidate)
        => state.Reach.Target(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(SurfaceTarget))).Map(target => state.Assign(candidate, target));

    // --- [PICTURES]

    private static Seq<string> Terms(MaterialDesign design)
        => [.. design.Steps.Bind(static step => step.Stage.Name.Cons(step.Base.Map(MaterialForm.Titled).ToSeq() + step.Name.ToSeq())), .. design.Images, .. design.Origin.ToSeq()];

    private static ItemPicture.Live Picture(StudioState state, MaterialDesign design, Option<uint> hash)
        => new((design, state.Bench.TileWidth, hash, state.Bench.Revision), size => DesignMaterial.Resolve(design, state.Document)
            .Bind(resolved => Drawn(resolved, size, state.Bench.TileWidth)));

    private static IO<ImageSource> Drawn(MaterialDesign design, SKSizeI size, UnitsNet.Length width)
        => MaterialBake.InBackground(IO.lift(design.Library).Bind(library => {
            int side = int.Max(size.Width, size.Height);
            return library.Pictured(design, side, static lease => MetalImages.Backed(lease, s_linear), MaterialLibrary.QuickSheet with {
                views = material_view_flags.whole,
                size = (float)width.Meters,
                texels = (uint)side,
                cells = (uint)side,
            });
        }));

    private static IO<ImageSource> Thumbnail(RenderMaterial material, SKSizeI size)
        => new ContentPreview(new System.Drawing.Size(size.Width, size.Height), new PreviewQuality.Quick()).Image(material)
            .Bind(found => IO.lift(found.Map(static image => (ImageSource)image).ToFin(Fault.Of(RhinoReason.Missing, material.Name))));
}
