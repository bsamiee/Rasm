using System.ComponentModel;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Draws an appearance on surfaces of a model without an edit, as a graphics processor can")]
public interface ISurfacePainter {
    [Description("Answers the surfaces it can't draw. A mapping lays the appearance on every surface of the object it is listed under")]
    IO<Seq<ReachedSurface>> Paint(MaterialAppearance appearance, Seq<ReachedSurface> surfaces, HashMap<Guid, TexturePlacement> mappings);

    IO<Unit> Clear { get; }
}

public sealed class MaterialPreview {
    private sealed record Request(MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement);

    private sealed record Laying(
        (MaterialTarget Target, Option<MaterialPlacement> Placement, Option<UnitsNet.Length> Repeat) Asked, Seq<ReachedSurface> Surfaces, HashMap<Guid, TexturePlacement> Mappings);

    private sealed record Dressing(HashSet<Guid> Covered, Option<ViewConduit> Conduit);

    private readonly RhinoDoc _document;
    private readonly EnvIO _scope;
    private readonly Option<ISurfacePainter> _painter;
    private readonly Atom<Option<Request>> _requested = Atom(Option<Request>.None);
    private readonly Ref<Option<Owned<ForkIO<Unit>>>> _work = Ref(Option<Owned<ForkIO<Unit>>>.None);
    private readonly Ref<Option<Owned<Laying>>> _laid = Ref(Option<Owned<Laying>>.None);
    private readonly Atom<Option<(Atom<ViewLine> Line, bool Opposite)>> _side = Atom(Option<(Atom<ViewLine> Line, bool Opposite)>.None);
    private readonly Ref<Option<Owned<Dressing>>> _dressed = Ref(Option<Owned<Dressing>>.None);
    private readonly Ref<Option<Owned<Unit>>> _shown = Ref(Option<Owned<Unit>>.None);

    private MaterialPreview(RhinoDoc document, EnvIO scope, Option<ISurfacePainter> painter) => (_document, _scope, _painter) = (document, scope, painter);

    public static IO<MaterialPreview> Open(RhinoDoc document, Option<IO<ISurfacePainter>> painter = default)
        => from scope in IO.env
           from painting in painter.Traverse(identity).As()
           let preview = new MaterialPreview(document, scope, painting)
           from followed in HostEvent.Of(preview._requested).Within(preview.Follow)
           from split in HostEvent.Of(preview._side).Within(_ => preview._painter.IsSome
               ? preview._requested.ValueIO.Bind(preview.Follow)
               : IO.lift(() => preview._dressed.Value).Bind(held => held.Traverse(owned => preview.Drawn(owned.Value)).As().Map(unit)))
           from changed in (DocumentEvents.AttributesChanged.In(document).Signal() + DocumentEvents.LayersChanged.In(document).Signal()
                   + DocumentEvents.MappingChanged.In(document).Signal() + DocumentEvents.ObjectMappingChanged.In(document).Signal()
                   + DocumentEvents.ObjectAdded.In(document).Signal() + DocumentEvents.ObjectUndeleted.In(document).Signal()
                   + Contents.Changes.In(document).Choose(preview.Shows))
               .PerTurn().Within(_ => Scopes.Clear(preview._laid) >> preview._requested.ValueIO.Bind(preview.Follow))
           from left in (DocumentEvents.ObjectReplacing.In(document).Choose(args => preview.Covers(args.ObjectId))
                   + DocumentEvents.ObjectDeleted.In(document).Choose(args => preview.Covers(args.ObjectId)) + DocumentEvents.UnitsChanged.In(document).Signal()
                   + DocumentEvents.BlocksChanged.In(document).Signal())
               .Within(_ => preview.Clear)
           from released in Scopes.Released(preview.Follow(None))
           select preview;

    public IO<Unit> Show(MaterialAppearance appearance, MaterialTarget target, Option<MaterialPlacement> placement = default, Option<(Atom<ViewLine> Line, bool Opposite)> side = default)
        => _side.SwapMaybeIO(prior => Conversions.Present(prior != side, side)).Map(unit).OnMainThread >> Requested(Some(new Request(appearance, target, placement)));

    public IO<Unit> Clear => Requested(None);

    private IO<Unit> Requested(Option<Request> next)
        => _requested.SwapMaybeIO(prior => Conversions.Present(prior != next, next)).Map(unit).OnMainThread;

    private Option<Unit> Covers(Guid owner) => Conversions.Present(_dressed.Value.Exists(held => held.Value.Covered.Contains(owner)), unit);

    private Option<Unit> Shows(ContentChange change)
        => _requested.Value.Bind(request => request.Appearance switch {
            StoredMaterial stored => Conversions.Present(change.Covers(stored.Content.Id), unit),
            _ => None,
        });

    // --- [DRAWING]

    private IO<Unit> Follow(Option<Request> request)
        => request.Match(
            Some: next => Scopes.Replace(_work, Scopes.Forked(Formed(next) | @catch(static error => !error.Is(Errors.Cancelled),
                error => Blank.OnMainThread >> IO.fail<Unit>(error)))).Map(unit),
            None: () => Scopes.Clear(_work) >> Blank).Scoped(Some(_scope));

    private IO<Unit> Blank => (_painter.Traverse(static painter => painter.Clear).As() >> Scopes.Clear(_shown) >> Scopes.Clear(_dressed) >> Scopes.Clear(_laid)).Scoped(Some(_scope));

    private IO<Unit> Drawn(Dressing dressing)
        => Scopes.Replace(_shown, dressing.Conduit.Traverse(conduit => (conduit with { Side = _side.Value }).Enable()).As().Map(unit))
            .Scoped(Some(_scope)).OnMainThread;

    private IO<Unit> Formed(Request request)
        => from content in IO.lift(() => request.Appearance is StoredMaterial { Content: IAppearanceContent stored } ? Some(stored) : None)
           from stated in content.Match(Some: static stored => stored.Appearance, None: () => IO.pure(request.Appearance))
           let placement = request.Placement.Map(static place => place.OnMesh())
           let shown = placement.Map(place => place.Applied(stated, channel: 1)).IfNone(stated)
           from laid in Laid(request.Target, placement, shown.Repeat)
           from left in Painted(request, shown, laid)
           let covered = toHashSet(laid.Surfaces.Bind(static row => row.Placed.Path))
           from drawn in left.IsEmpty
               ? Replaced(request, IO.pure(new Dressing(covered, None)))
               : content.Match(Some: stored => stored.Simulated(_document, shown), None: () => shown.Simulated(_document))
                   .IterM(stage => stage.Bind(surface => Replaced(request, Dressed(left, laid.Mappings, surface).Map(conduit => new Dressing(covered, Some(conduit))))))
           select unit;

    private IO<Laying> Laid(MaterialTarget target, Option<MaterialPlacement> placement, Option<UnitsNet.Length> repeat) {
        (MaterialTarget, Option<MaterialPlacement>, Option<UnitsNet.Length>) asked = (target, placement, repeat);
        return IO.lift(() => _laid.Value.Map(static held => held.Value).Filter(held => held.Asked == asked)).Bind(held => held.Match(
            Some: IO.pure,
            None: () => Scopes.Replace(_laid,
                from rows in target.Reached(_document)
                from mappings in placement.Traverse(place => target.Laid(_document, place, repeat, channel: 1)).As().Map(static found => found.IfNone(HashMap<Guid, TexturePlacement>()))
                select new Laying(asked, rows, mappings)))).Scoped(Some(_scope)).OnMainThread;
    }

    private IO<Seq<ReachedSurface>> Painted(Request request, MaterialAppearance appearance, Laying laid)
        => IO.lift(() => (_requested.Value == Some(request), _side.Value.IsSome)).Bind(state => state switch {
            (false, _) => IO.pure(Seq<ReachedSurface>()),
            (true, false) => _painter.Match(Some: painter => painter.Paint(appearance, laid.Surfaces, laid.Mappings), None: () => IO.pure(laid.Surfaces)),
            (true, true) => _painter.Traverse(static painter => painter.Clear).As().Map(_ => laid.Surfaces),
        }).OnMainThread;

    private IO<Unit> Replaced(Request request, IO<Dressing> dressed)
        => when(IO.lift(() => _requested.Value == Some(request)),
            Scopes.Replace(_dressed, dressed.Bind(dressing => Drawn(dressing).Map(_ => dressing)))
                .Map(unit).Scoped(Some(_scope))).As().OnMainThread;

    private IO<ViewConduit> Dressed(Seq<ReachedSurface> rows, HashMap<Guid, TexturePlacement> laid, Material simulated)
        => from surface in use(() => new Material(simulated))
           from shading in use(() => new DisplayMaterial(surface))
           let split = rows.Map(row => (Row: row, Restyled: laid.IsEmpty && row.Faces.IsEmpty && row.Placed.Within.IsEmpty)).Strict()
           let whole = split.Filter(static held => held.Restyled).Map(static held => held.Row.Placed.Object.Id).Strict()
           from listed in IO.lift(() => _document.Objects.FindByObjectType(ObjectType.ClipPlane).OfType<ClippingPlaneObject>().Any(static plane => plane.ClippingPlaneGeometry.ParticipationListsEnabled))
           from graphics in Shaded(split.Filter(static held => !held.Restyled && held.Row.Placed.Shows()).Map(static held => held.Row).Strict(), shading, laid, listed)
           let raised = new Graphic.Held(new DrawState { ZBiasMode = ZBiasMode.TowardsCamera }, graphics)
           select new ViewConduit(_document) {
               Presence = ConduitPresence.LiveOnly,
               Graphics = Atom(graphics.IsEmpty ? [] : Seq<Graphic>(raised)),
               Looks = Atom(whole.IsEmpty ? [] : Seq(new ObjectLook(new ObjectScope { Objects = whole }) { Material = surface })),
           };

    [Description("One drawing for each placement, and one for each object where a clipping plane lists what it cuts or spares")]
    private static IO<Seq<Graphic>> Shaded(Seq<ReachedSurface> rows, DisplayMaterial shading, HashMap<Guid, TexturePlacement> laid, bool listed)
        => toSeq(rows.DistinctBy(static row => (row.Placed.Object.RuntimeSerialNumber, row.Faces)))
            .MapM(row => Drawable(row, laid.Find(row.Placed.Object.Id)).Map(shapes => ((row.Placed.Object.RuntimeSerialNumber, row.Faces), shapes)))
            .Map(static drawn => toHashMap(drawn))
            .Map(shapes => toSeq(rows.GroupBy(row => (row.Placed.Placement, Path: listed ? row.Placed.Path : []))).Map(placed => {
                Graphic graphic = new Graphic.Geometry(shading, toSeq(placed).Bind(row => shapes[(row.Placed.Object.RuntimeSerialNumber, row.Faces)]).Strict());
                (Transform placement, Seq<Guid> path) = placed.Key;
                return (Graphic)new Graphic.Held(new DrawState { ModelTransform = Conversions.Present(!placement.IsIdentity, placement), StandsFor = path }, [graphic]);
            }).Strict());

    private static IO<Seq<GeometryBase>> Drawable(ReachedSurface row, Option<TexturePlacement> mapping)
        => row.Placed.Object.Geometry.DuplicateFaces(row.Faces).Bind(shape => mapping.Match(
            Some: projection => use(Calls.Of(() => row.Placed.Object.GetRenderMeshParameters())).Bind(meshing => projection.Projected(meshing, shape))
                .Map(static meshes => meshes.Map<GeometryBase>(static mesh => mesh).Strict()),
            None: () => shape is Surface surface
                ? Scopes.Acquired(Calls.Of(() => Brep.TryConvertBrep(surface))).Map(static brep => Seq<GeometryBase>(brep))
                : IO.pure(Seq(shape))));
}
