using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.Grasshopper.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SurfacePiece(GeometryBase Shape, Seq<ComponentIndex> Faces);

internal sealed record TextureLayout(MaterialPlacement At, Seq<GeometryBase> Shapes, Seq<SurfacePiece> Pieces) {
    internal const int Channel = 1;

    internal IO<HashMap<SurfacePiece, Seq<Mesh>>> Meshed(RhinoDoc document)
        => (from meshing in use(Calls.Of(() => MeshingParameters.DocumentCurrentSetting(document)))
            from laid in At.OnMesh().Laid(document, None, Channel, Shapes.Map(static shape => (shape, Transform.Identity)).Strict())
            let placed = toHashMap(Shapes.Zip(laid))
            from meshes in Pieces.MapM(piece => Meshed(piece, placed, meshing).Map(made => (piece, made)))
            select toHashMap(meshes)).OnMainThread;

    private IO<Seq<Mesh>> Meshed(SurfacePiece piece, HashMap<GeometryBase, TexturePlacement> placed, MeshingParameters meshing)
        => from at in IO.lift(() => placed.Find(piece.Shape).ToFin(Fault.Of(RhinoReason.Missing, At.Shape)))
           from part in piece.Shape.DuplicateFaces(piece.Faces)
           from meshes in at.Projected(meshing, part)
           select meshes;
}

internal sealed record MaterialSurfaces(MaterialAppearance Appearance, bool Raised, Seq<(SurfacePiece Piece, Transform Motion, Option<TextureLayout> Layout)> Surfaces) {
    private sealed record Sheet(MaterialPlacement At, Option<GeometryBase> Alone, Option<(Guid Output, Option<PartBlock> Block, Option<string> Worn)> Joined);

    private sealed record Row(PlacedShape Shape, SurfacePiece Piece, MaterialAppearance Appearance, bool Raised, bool Shown, Option<Sheet> Sheet) {
        internal Option<UnitsNet.Length> Width { get; } = Sheet.Bind(static sheet => sheet.At.Width) || Appearance.Repeat || Shape.Repeat;
    }

    internal Seq<TextureLayout> Layouts => Surfaces.Choose(static surface => surface.Layout).Distinct().Strict();

    internal static Seq<MaterialSurfaces> Of(Seq<(PlacedShape Shape, Guid Output, bool Raised, bool Shown)> shapes) {
        Seq<Row> rows = shapes.Bind(static row => {
            Option<Sheet> sheet = row.Shape.Placement.Map(at => at.JoinsShapes
                ? new Sheet(at, None, Some((row.Output, row.Shape.Block, row.Shape.Worn)))
                : new Sheet(at, Some(row.Shape.Shape), None));
            return row.Shape.Surfaces().Map(surface => new Row(
                row.Shape, new SurfacePiece(row.Shape.Shape, surface.Faces), surface.Material.Appearance, row.Raised || !row.Shape.HasMaterial, row.Shown, sheet));
        }).Strict();
        HashMap<(Option<Sheet> Sheet, Option<UnitsNet.Length> Width), TextureLayout> layouts = toHashMap(
            toSeq(rows.GroupBy(static row => row.Sheet)).Bind(static sheet => sheet.Key.ToSeq().Bind(laid => Laid(laid, toSeq(sheet).Strict()))
                .Map(layout => ((sheet.Key, layout.At.Width), layout))));
        return toSeq(rows.Filter(static row => row.Shown).GroupBy(static row => (row.Appearance, HasPlacement: row.Sheet.IsSome, row.Width, row.Raised)))
            .Map(worn => new MaterialSurfaces(
                worn.Key.HasPlacement ? worn.Key.Appearance.Mapped(TextureLayout.Channel, worn.Key.Width) : worn.Key.Appearance, worn.Key.Raised,
                toSeq(worn).Map(row => (row.Piece, row.Shape.Motion, layouts.Find((row.Sheet, row.Width)))).Strict())).Strict();
    }

    private static Seq<TextureLayout> Laid(Sheet sheet, Seq<Row> rows) {
        Seq<GeometryBase> shapes = rows.Map(static row => row.Piece.Shape).Distinct().Strict();
        return toSeq(rows.Filter(static row => row.Shown).GroupBy(static row => row.Width))
            .Map(sized => new TextureLayout(sheet.At with { Width = sized.Key }, shapes, toSeq(sized).Map(static row => row.Piece).Distinct().Strict())).Strict();
    }

    internal Seq<Figure> Figures(DisplayMaterial material, Func<TextureLayout, Option<HashMap<SurfacePiece, Seq<Mesh>>>> meshes)
        => Surfaces.Map(Figure (surface) => new Figure.Held(
            new DrawState {
                ModelTransform = Conversions.Present(!surface.Motion.IsIdentity, surface.Motion),
                ZBiasMode = Conversions.Present(Raised, ZBiasMode.TowardsCamera),
            },
            [surface.Layout.Bind(meshes).Bind(placed => placed.Find(surface.Piece)).Match(
                Some: placed => new Figure.Shaded(placed.Map(static GeometryBase (mesh) => mesh), material),
                None: () => new Figure.Shaded([surface.Piece.Shape], material) { Faces = surface.Piece.Faces })]));
}

internal sealed class ModelDrawing {
    private readonly Atom<Seq<MaterialSurfaces>> _surfaces = Atom(Seq<MaterialSurfaces>());
    private readonly Atom<Seq<Figure>> _figures = Atom(Seq<Figure>());
    private readonly Ref<Option<Owned<uint>>> _conduit = Ref(Option<Owned<uint>>.None);
    private readonly Ref<HashMap<MaterialAppearance, Owned<Ref<Option<Owned<DisplayMaterial>>>>>> _materials =
        Ref(HashMap<MaterialAppearance, Owned<Ref<Option<Owned<DisplayMaterial>>>>>());
    private readonly Ref<HashMap<TextureLayout, Owned<HashMap<SurfacePiece, Seq<Mesh>>>>> _meshes = Ref(HashMap<TextureLayout, Owned<HashMap<SurfacePiece, Seq<Mesh>>>>());

    internal BoundingBox Bounds => _figures.Value.Fold(BoundingBox.Empty, static (box, figure) => BoundingBox.Union(box, figure.Bounds));

    internal BoundingBox BoundsIn(RhinoDoc model) => _conduit.Value.Exists(held => held.Value == model.RuntimeSerialNumber) ? Bounds : BoundingBox.Empty;

    // --- [LIFECYCLE]

    internal IO<Unit> Show(RhinoDoc document, Seq<MaterialSurfaces> surfaces)
        => from held in _conduit.ValueIO
           from left in when(held.Exists(shown => shown.Value != document.RuntimeSerialNumber), Clear).As()
           from dressed in Opened(_materials, surfaces.Map(static shown => shown.Appearance), appearance => Dressed(document, appearance))
           from meshed in Opened(_meshes, surfaces.Bind(static shown => shown.Layouts), layout => layout.Meshed(document))
           from conduit in _conduit.ValueIO
           from attached in when(conduit.IsNone, Scopes.Replace(_conduit, Attached(document)).Map(unit)).As()
           from settled in Settled(surfaces)
           select unit;

    internal IO<Unit> Clear => Settled([]).Ensuring(Scopes.Clear(_conduit));

    private IO<Unit> Settled(Seq<MaterialSurfaces> surfaces) {
        HashSet<MaterialAppearance> worn = toHashSet(surfaces.Map(static shown => shown.Appearance));
        HashSet<TextureLayout> laid = toHashSet(surfaces.Bind(static shown => shown.Layouts));
        return from prior in _surfaces.ValueIO
               from drawn in when(prior != surfaces, (_surfaces.SwapIO(_ => surfaces) >> IO.lift(Drawn)).OnMainThread).As()
               from undressed in SolvedPreview.Cleared(_materials, appearance => !worn.Contains(appearance))
               from unmeshed in SolvedPreview.Cleared(_meshes, layout => !laid.Contains(layout))
               select unit;
    }

    private Unit Drawn()
        => ignore(_figures.Swap(_ => _surfaces.Value.Bind(shown => _materials.Value.Find(shown.Appearance).Bind(static slot => slot.Value.Value).ToSeq().Bind(material =>
            shown.Figures(material.Value, layout => _meshes.Value.Find(layout).Map(static meshes => meshes.Value)))).Strict()));

    private IO<uint> Attached(RhinoDoc document)
        => new ViewConduit {
            Binding = new ConduitBinding(document, new ViewportSet.Every(ViewTypeFilter.All, Details: true)),
            PostDrawObjects = [_figures],
        }.Enable(new Redraw.AllViews(Deferred: true)).Map(_ => document.RuntimeSerialNumber);

    // --- [RESOURCES]

    private IO<Ref<Option<Owned<DisplayMaterial>>>> Dressed(RhinoDoc document, MaterialAppearance appearance) {
        IO<Seq<IO<Material>>> simulated = IO.lift(() => appearance.Simulated(document).Strict());
        return from slot in IO.lift(static () => Ref(Option<Owned<DisplayMaterial>>.None))
               from stages in simulated
               from worn in stages switch {
                   [var only] => Worn(slot, only),
                   _ => Scopes.Started<Unit>(ready => stages.IterM(stage => Worn(slot, stage) >> ready(unit))),
               }
               from followed in appearance switch {
                   StoredMaterial { Content.Id: var content } => Contents.Changes.In(document).Choose(change => Conversions.Present(change.Covers(content), unit)).PerTurn()
                       .Within(_ => simulated.Bind(edited => edited.IterM(stage => Worn(slot, stage)))),
                   _ => unitIO,
               }
               select slot;
    }

    private IO<Unit> Worn(Ref<Option<Owned<DisplayMaterial>>> slot, IO<Material> stage)
        => from next in Scopes.Owned(Surfaced(stage))
           from prior in slot.Exchange(_ => Some(next))
           from drawn in when(prior.IsSome, IO.lift(Drawn).OnMainThread).As()
           from released in prior.Traverse(static held => held.Release).As()
           select unit;

    private static IO<DisplayMaterial> Surfaced(IO<Material> stage) => stage.Bind(static material => use(() => new DisplayMaterial(material)).OnMainThread);

    private static IO<Unit> Opened<TKey, T>(Ref<HashMap<TKey, Owned<T>>> slots, Seq<TKey> wanted, Func<TKey, IO<T>> open)
        => slots.ValueIO.Bind(held => wanted.Distinct().Filter(key => !held.ContainsKey(key)).Strict().MapM(key => Scopes.Replace(slots, key, open(key)).Map(unit)
            | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error, nameof(ModelDrawing)))))).Map(unit);
}
