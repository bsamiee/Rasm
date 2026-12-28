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

internal sealed record ShadedSurface(GeometryBase Shape, Seq<ComponentIndex> Faces, Transform Motion);

internal sealed record PlacedSurfaces(MaterialPlacement At, Option<UnitsNet.Length> Repeat, Seq<ShadedSurface> Surfaces) {
    internal const int Channel = 1;

    internal IO<Seq<Seq<Mesh>>> Meshed(RhinoDoc document)
        => Surfaces.MapM(static surface => surface.Shape.DuplicateFaces(surface.Faces).Map(shape => (Shape: shape, surface.Motion)))
            .Bind(shapes => At.Meshed(document, Repeat, Channel, shapes.Strict()));
}

internal sealed record MaterialSurfaces(MaterialAppearance Appearance, bool Raised, Seq<ShadedSurface> Surfaces) {
    internal Option<PlacedSurfaces> Placed { get; private init; }

    internal static Seq<MaterialSurfaces> Of(Seq<(PlacedShape Shape, bool Raised)> shapes)
        => toSeq(shapes.Bind(static row => row.Shape.Surfaces().Map(surface => (row.Shape, surface.Faces, surface.Material, Raised: row.Raised || !row.Shape.HasMaterial)))
            .GroupBy(static row => (row.Material.Material, At: row.Material.Placement.Map(static held => held.At), row.Raised))).Map(static rows => {
                MaterialAppearance stated = rows.Key.Material.Appearance;
                return new MaterialSurfaces(rows.Key.At.Map(at => stated.Mapped(PlacedSurfaces.Channel, at.Width || stated.Repeat)).IfNone(stated), rows.Key.Raised,
                    toSeq(rows).Map(static row => new ShadedSurface(row.Shape.Shape, row.Faces, row.Shape.Motion)).Strict()) {
                    Placed = rows.Key.At.Map(at => new PlacedSurfaces(at, stated.Repeat, toSeq(rows).Map(static row =>
                        new ShadedSurface(row.Shape.Shape, row.Faces, row.Material.Placement.Map(static held => held.Motion).IfNone(Transform.Identity))).Strict())),
                };
            }).Strict();

    internal Seq<Figure> Figures(DisplayMaterial material, Option<Seq<Seq<Mesh>>> meshes)
        => Surfaces.Map(Figure (surface, index) => new Figure.Held(
            new DrawState {
                ModelTransform = Conversions.Present(!surface.Motion.IsIdentity, surface.Motion),
                ZBiasMode = Conversions.Present(Raised, ZBiasMode.TowardsCamera),
            },
            [meshes.Bind(placed => placed.At(index)).Match(
                Some: placed => new Figure.Shaded(placed.Map(static GeometryBase (mesh) => mesh), material),
                None: () => new Figure.Shaded([surface.Shape], material) { Faces = surface.Faces })]));
}

internal sealed class ModelDrawing {
    private readonly Atom<Seq<MaterialSurfaces>> _surfaces = Atom(Seq<MaterialSurfaces>());
    private readonly Atom<Seq<Figure>> _figures = Atom(Seq<Figure>());
    private readonly Ref<Option<Owned<uint>>> _conduit = Ref(Option<Owned<uint>>.None);
    private readonly Ref<HashMap<MaterialAppearance, Owned<Ref<Option<Owned<DisplayMaterial>>>>>> _materials =
        Ref(HashMap<MaterialAppearance, Owned<Ref<Option<Owned<DisplayMaterial>>>>>());
    private readonly Ref<HashMap<PlacedSurfaces, Owned<Seq<Seq<Mesh>>>>> _meshes = Ref(HashMap<PlacedSurfaces, Owned<Seq<Seq<Mesh>>>>());

    internal BoundingBox Bounds => _figures.Value.Fold(BoundingBox.Empty, static (box, figure) => BoundingBox.Union(box, figure.Bounds));

    internal BoundingBox BoundsIn(RhinoDoc model) => _conduit.Value.Exists(held => held.Value == model.RuntimeSerialNumber) ? Bounds : BoundingBox.Empty;

    // --- [LIFECYCLE]

    internal IO<Unit> Show(RhinoDoc document, Seq<MaterialSurfaces> surfaces)
        => from held in _conduit.ValueIO
           from left in when(held.Exists(shown => shown.Value != document.RuntimeSerialNumber), Clear).As()
           from dressed in Opened(_materials, surfaces.Map(static shown => shown.Appearance), appearance => Dressed(document, appearance))
           from meshed in Opened(_meshes, surfaces.Choose(static shown => shown.Placed), placed => placed.Meshed(document))
           from conduit in _conduit.ValueIO
           from attached in when(conduit.IsNone, Scopes.Replace(_conduit, Attached(document)).Map(unit)).As()
           from settled in Settled(surfaces)
           select unit;

    internal IO<Unit> Clear => Settled([]).Ensuring(Scopes.Clear(_conduit));

    private IO<Unit> Settled(Seq<MaterialSurfaces> surfaces) {
        HashSet<MaterialAppearance> worn = toHashSet(surfaces.Map(static shown => shown.Appearance));
        HashSet<PlacedSurfaces> placed = toHashSet(surfaces.Choose(static shown => shown.Placed));
        return from prior in _surfaces.ValueIO
               from drawn in when(prior != surfaces, (_surfaces.SwapIO(_ => surfaces) >> IO.lift(Drawn)).OnMainThread).As()
               from undressed in SolvedPreview.Cleared(_materials, appearance => !worn.Contains(appearance))
               from unmeshed in SolvedPreview.Cleared(_meshes, surface => !placed.Contains(surface))
               select unit;
    }

    private Unit Drawn()
        => ignore(_figures.Swap(_ => _surfaces.Value.Bind(shown => _materials.Value.Find(shown.Appearance).Bind(static slot => slot.Value.Value).ToSeq().Bind(material =>
            shown.Figures(material.Value, shown.Placed.Bind(placed => _meshes.Value.Find(placed)).Map(static meshes => meshes.Value)))).Strict()));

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
