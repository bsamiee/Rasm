using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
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
    private sealed record Sheet(MaterialPlacement At, Either<GeometryBase, (Option<Guid> Output, Option<PartBlock> Block, Option<string> Body)> Over);

    private sealed record Row(PlacedShape Shape, SurfacePiece Piece, PartMaterial Material, bool Raised, bool Shown, Option<Sheet> Sheet) {
        internal Option<UnitsNet.Length> Width { get; } = Shape.Part.Width(Material);
    }

    internal Seq<TextureLayout> Layouts => Surfaces.Choose(static surface => surface.Layout);

    internal static Seq<MaterialSurfaces> Of(Seq<(PlacedShape Shape, Option<Guid> Output, bool Raised, bool Shown)> shapes) {
        Seq<Row> rows = shapes.Bind(static row => {
            Option<Sheet> sheet = row.Shape.Part.Sheet.Map(stated => new Sheet(stated.At, stated.At.JoinsShapes ? (row.Output, row.Shape.Block, stated.Body) : row.Shape.Shape));
            return row.Shape.Surfaces().Map(surface => new Row(
                row.Shape, new SurfacePiece(row.Shape.Shape, surface.Faces), surface.Material, row.Raised || !row.Shape.HasMaterial, row.Shown, sheet));
        }).Strict();
        HashMap<(Option<Sheet> Sheet, Option<UnitsNet.Length> Width), TextureLayout> layouts = toHashMap(
            toSeq(rows.GroupBy(static row => row.Sheet)).Bind(static sheet => sheet.Key.ToSeq().Bind(laid => Laid(laid, toSeq(sheet).Strict()))
                .Map(layout => ((sheet.Key, layout.At.Width), layout))));
        return toSeq(rows.Filter(static row => row.Shown).GroupBy(static row => (row.Material.Appearance, HasPlacement: row.Sheet.IsSome, row.Width, row.Raised)))
            .Map(worn => new MaterialSurfaces(
                worn.Key.HasPlacement ? worn.Key.Appearance.Mapped(TextureLayout.Channel, worn.Key.Width) : worn.Key.Appearance, worn.Key.Raised,
                toSeq(worn).Map(row => (row.Piece, row.Shape.Motion, layouts.Find((row.Sheet, row.Width)))).Strict())).Strict();
    }

    private static Seq<TextureLayout> Laid(Sheet sheet, Seq<Row> rows) {
        Seq<GeometryBase> shapes = rows.Map(static row => row.Piece.Shape).Distinct().Strict();
        return toSeq(rows.Filter(static row => row.Shown).GroupBy(static row => row.Width))
            .Map(sized => new TextureLayout(sheet.At with { Width = sized.Key }, shapes, toSeq(sized).Map(static row => row.Piece).Distinct().Strict())).Strict();
    }

    internal Seq<Graphic> Graphics(DisplayMaterial material, Func<TextureLayout, Option<HashMap<SurfacePiece, Seq<Mesh>>>> meshes)
        => Surfaces.Map(Graphic (surface) => new Graphic.Held(
            new DrawState {
                ModelTransform = Conversions.Present(!surface.Motion.IsIdentity, surface.Motion),
                ZBiasMode = Conversions.Present(Raised, ZBiasMode.TowardsCamera),
            },
            [surface.Layout.Bind(meshes).Bind(placed => placed.Find(surface.Piece)).Match(
                Some: placed => new Graphic.Geometry(material, placed.Map(static GeometryBase (mesh) => mesh)),
                None: () => new Graphic.Geometry(material, surface.Piece.Shape) { Faces = surface.Piece.Faces })]));
}

internal sealed class ModelDrawing {
    private readonly Ref<Seq<MaterialSurfaces>> _surfaces = Ref(Seq<MaterialSurfaces>());
    private readonly Atom<Seq<Graphic>> _graphics = Atom(Seq<Graphic>());
    private readonly Ref<Option<Owned<uint>>> _conduit = Ref(Option<Owned<uint>>.None);

    private readonly Ref<HashMap<MaterialAppearance, Owned<Ref<Option<Owned<DisplayMaterial>>>>>> _materials =
        Ref(HashMap<MaterialAppearance, Owned<Ref<Option<Owned<DisplayMaterial>>>>>());

    private readonly Ref<HashMap<TextureLayout, Owned<HashMap<SurfacePiece, Seq<Mesh>>>>> _meshes = Ref(HashMap<TextureLayout, Owned<HashMap<SurfacePiece, Seq<Mesh>>>>());

    internal BoundingBox Bounds => _graphics.Value.Fold(BoundingBox.Empty, static (box, graphic) => BoundingBox.Union(box, graphic.Bounds));
    internal long Revision { get; private set; }

    internal BoundingBox BoundsIn(RhinoDoc model) => _conduit.Value.Exists(held => held.Value == model.RuntimeSerialNumber) ? Bounds : BoundingBox.Empty;

    // --- [LIFECYCLE]

    internal IO<Unit> Show(RhinoDoc document, Seq<MaterialSurfaces> surfaces)
        => from held in _conduit.ValueIO
           from attached in unless(held.Exists(shown => shown.Value == document.RuntimeSerialNumber),
               when(held.IsSome, Clear).As() >> Scopes.Replace(_conduit, Attached(document)).Map(unit)).As()
           let worn = toHashSet(surfaces.Map(static shown => shown.Appearance))
           let laid = toHashSet(surfaces.Bind(static shown => shown.Layouts))
           from dressed in Opened(_materials, worn, appearance => Dressed(document, appearance))
           from meshed in Opened(_meshes, laid, layout => layout.Meshed(document))
           from settled in Settled(surfaces, worn, laid, dressed || meshed)
           select unit;

    internal IO<Unit> Clear => Settled([], [], [], changed: false).Ensuring(Scopes.Clear(_conduit));

    private IO<Unit> Settled(Seq<MaterialSurfaces> surfaces, HashSet<MaterialAppearance> worn, HashSet<TextureLayout> laid, bool changed)
        => from prior in _surfaces.Exchange(_ => surfaces).OnMainThread
           from drawn in when(changed || prior != surfaces, IO.lift(Drawn).OnMainThread).As()
           from retired in Scopes.Clear(_materials, (appearance, _) => !worn.Contains(appearance))
               .Ensuring(Scopes.Clear(_meshes, (layout, _) => !laid.Contains(layout)))
           select unit;

    private Unit Drawn() {
        Seq<Graphic> graphics = _surfaces.Value.Bind(shown => _materials.Value.Find(shown.Appearance).Bind(static slot => slot.Value.Value).ToSeq().Bind(material =>
            shown.Graphics(material.Value, layout => _meshes.Value.Find(layout).Map(static meshes => meshes.Value)))).Strict();
        Revision++;
        return ignore(_graphics.Swap(_ => graphics));
    }

    private IO<uint> Attached(RhinoDoc document)
        => new ViewConduit(document) { Graphics = _graphics }.Enable().Map(_ => document.RuntimeSerialNumber);

    // --- [RESOURCES]

    private IO<Ref<Option<Owned<DisplayMaterial>>>> Dressed(RhinoDoc document, MaterialAppearance appearance) {
        IO<Seq<IO<Material>>> simulated = IO.lift(() => appearance.Simulated(document).Strict()).OnMainThread;
        return from slot in IO.lift(static () => Ref(Option<Owned<DisplayMaterial>>.None))
               from stages in simulated
               from worn in stages switch {
                   [var only] => Worn(slot, only),
                   _ => Scopes.Started<Unit>(ready => stages.IterM(stage => Worn(slot, stage) >> ready(unit))),
               }
               from followed in appearance switch {
                   StoredMaterial { Content.Id: var content } => Contents.Changes.In(document).Choose(change => Conversions.Present(change.Covers(content), unit)).Signal(perTurn: true)
                       .Within(_ => simulated.Bind(edited => edited.IterM(stage => Worn(slot, stage)))),
                   _ => unitIO,
               }
               select slot;
    }

    private IO<Unit> Worn(Ref<Option<Owned<DisplayMaterial>>> slot, IO<Material> stage)
        => Scopes.Owned(stage.Bind(static material => use(() => new DisplayMaterial(material)).OnMainThread))
            .Bind(next => slot.Exchange(_ => Some(next)).Bind(prior => prior.Traverse(held =>
                IO.lift(Drawn).Bind(_ => held.Release)).As().Map(unit)).OnMainThread.Uninterrupted);

    private static IO<bool> Opened<TKey, T>(Ref<HashMap<TKey, Owned<T>>> slots, HashSet<TKey> wanted, Func<TKey, IO<T>> open)
        => from held in slots.ValueIO
           from opened in toSeq(wanted).Filter(key => !held.ContainsKey(key)).IterM(key => Scopes.Replace(slots, key, open(key)).Map(unit)
               | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error, nameof(ModelDrawing)))))
           from current in slots.ValueIO
           select current.Count != held.Count;
}
