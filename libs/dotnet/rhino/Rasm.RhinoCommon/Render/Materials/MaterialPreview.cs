using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class MaterialPreview {
    private sealed record Request(MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement);

    private sealed record Dressing(HashSet<Guid> Covered, Option<ViewConduit> Conduit);

    private readonly RhinoDoc _document;
    private readonly EnvIO _scope;
    private readonly Atom<Option<Request>> _requested = Atom(Option<Request>.None);
    private readonly Ref<Option<Owned<ForkIO<Unit>>>> _work = Ref(Option<Owned<ForkIO<Unit>>>.None);
    private readonly Atom<Option<ViewSide>> _side = Atom(Option<ViewSide>.None);
    private readonly Ref<Option<Owned<Dressing>>> _dressed = Ref(Option<Owned<Dressing>>.None);
    private readonly Ref<Option<Owned<Unit>>> _shown = Ref(Option<Owned<Unit>>.None);

    private MaterialPreview(RhinoDoc document, EnvIO scope) => (_document, _scope) = (document, scope);

    public static IO<MaterialPreview> Open(RhinoDoc document)
        => from scope in IO.env
           let preview = new MaterialPreview(document, scope)
           from followed in HostEvent.Of(preview._requested).Within(preview.Follow)
           from split in HostEvent.Of(preview._side).Within(_ => IO.lift(() => preview._dressed.Value).Bind(held => held.Traverse(owned => preview.Drawn(owned.Value)).As().Map(unit)))
           from changed in (DocumentEvents.AttributesChanged.In(document).Signal() + DocumentEvents.LayersChanged.In(document).Signal()
                   + DocumentEvents.MappingChanged.In(document).Signal() + DocumentEvents.ObjectMappingChanged.In(document).Signal()
                   + Contents.Changes.In(document).Choose(preview.Shows))
               .PerTurn().Within(_ => preview._requested.ValueIO.Bind(preview.Follow))
           from left in (DocumentEvents.ObjectReplacing.In(document).Choose(args => preview.Covers(args.ObjectId))
                   + DocumentEvents.ObjectDeleted.In(document).Choose(args => preview.Covers(args.ObjectId)) + DocumentEvents.UnitsChanged.In(document).Signal()
                   + DocumentEvents.BlocksChanged.In(document).Signal())
               .Within(_ => preview.Clear)
           from released in Scopes.Released(preview.Follow(None))
           select preview;

    public IO<Unit> Show(MaterialAppearance appearance, MaterialTarget target, Option<MaterialPlacement> placement = default, Option<ViewSide> side = default)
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
            Some: next => Scopes.Replace(_work, Scopes.Forked(+(Formed(next) | @catch(static error => !error.Is(Errors.Cancelled),
                error => Blank.OnMainThread >> IO.fail<Unit>(error))))).Map(unit),
            None: () => Scopes.Clear(_work) >> Blank).Scoped(Some(_scope));

    private IO<Unit> Blank => (Scopes.Clear(_shown) >> Scopes.Clear(_dressed)).Scoped(Some(_scope));

    private IO<Unit> Drawn(Dressing dressing)
        => Scopes.Replace(_shown, dressing.Conduit.Traverse(conduit => (conduit with { Side = _side.Value }).Enable(new Redraw.AllViews(Deferred: true))).As().Map(unit))
            .Scoped(Some(_scope)).OnMainThread;

    private IO<Unit> Formed(Request request)
        => from content in IO.lift(() => request.Appearance is StoredMaterial { Content: IAppearanceContent stored } ? Some(stored) : None)
           from stated in content.Match(Some: static stored => stored.Appearance, None: () => IO.pure(request.Appearance))
           let placement = request.Placement.Map(static place => place.OnMesh)
           let shown = placement.Map(place => place.Applied(stated, channel: 1)).IfNone(stated)
           from drawn in content.Match(Some: stored => stored.Simulated(_document, shown), None: () => shown.Simulated(_document))
               .IterM(stage => stage.Bind(surface => Replaced(request, shown, placement, surface)))
           select unit;

    private IO<Unit> Replaced(Request request, MaterialAppearance appearance, Option<MaterialPlacement> placement, Material simulated)
        => when(IO.lift(() => _requested.Value == Some(request)),
            Scopes.Replace(_dressed, Dressed(request.Target, appearance, placement, simulated).Bind(dressing => Drawn(dressing).Map(_ => dressing)))
                .Map(unit).Scoped(Some(_scope))).As().OnMainThread;

    private IO<Dressing> Dressed(MaterialTarget target, MaterialAppearance appearance, Option<MaterialPlacement> placement, Material simulated)
        => from rows in target.Reached(_document)
           from laid in placement.Traverse(place => target.Laid(_document, place, appearance.Repeat, channel: 1)).As().Map(static found => found.IfNone(HashMap<Guid, TexturePlacement>()))
           from surface in use(() => new Material(simulated))
           from shading in use(() => new DisplayMaterial(surface))
           let split = rows.Map(row => (Row: row, Restyled: laid.IsEmpty && row.Faces.IsEmpty && row.Placed.Within.IsEmpty)).Strict()
           let whole = split.Filter(static held => held.Restyled).Map(static held => held.Row.Placed.Object.Id).Strict()
           from figures in Shaded(split.Filter(static held => !held.Restyled && held.Row.Placed.Shows()).Map(static held => held.Row).Strict(), shading, laid)
           let raised = new Figure.Held(new DrawState { ZBiasMode = ZBiasMode.TowardsCamera }, figures)
           select new Dressing(toHashSet(rows.Bind(static row => row.Placed.Path)), Conversions.Present(!rows.IsEmpty, new ViewConduit {
               Binding = new ConduitBinding(_document, new ViewportSet.Every(ViewTypeFilter.All, Details: true)),
               InCaptures = false,
               PostDrawObjects = Conversions.Present(!figures.IsEmpty, new StageDrawing(Seq<Figure>(raised))).ToSeq(),
               Looks = Conversions.Present(!whole.IsEmpty, Atom(Seq(new ObjectLook(new ObjectScope { Objects = whole }) { Material = surface }))),
           }));

    private static IO<Seq<Figure>> Shaded(Seq<ReachedSurface> rows, DisplayMaterial shading, HashMap<Guid, TexturePlacement> laid)
        => toSeq(rows.DistinctBy(static row => (row.Placed.Object.RuntimeSerialNumber, row.Faces)))
            .MapM(row => Drawable(row, laid.Find(row.Placed.Object.Id)).Map(shapes => ((row.Placed.Object.RuntimeSerialNumber, row.Faces), shapes)))
            .Map(static drawn => toHashMap(drawn))
            .Map(shapes => toSeq(rows.GroupBy(static row => row.Placed.Placement)).Map(placed => {
                Figure figure = new Figure.Shaded(toSeq(placed).Bind(row => shapes[(row.Placed.Object.RuntimeSerialNumber, row.Faces)]).Strict(), shading);
                return placed.Key.IsIdentity ? figure : new Figure.Held(new DrawState { ModelTransform = placed.Key }, [figure]);
            }).Strict());

    private static IO<Seq<GeometryBase>> Drawable(ReachedSurface row, Option<TexturePlacement> mapping)
        => row.Placed.Object.Geometry.DuplicateFaces(row.Faces).Bind(shape => mapping.Match(
            Some: projection => use(Calls.Of(() => row.Placed.Object.GetRenderMeshParameters())).Bind(meshing => projection.Projected(meshing, shape))
                .Map(static meshes => meshes.Map<GeometryBase>(static mesh => mesh).Strict()),
            None: () => shape is Surface surface
                ? Scopes.Acquired(Calls.Of(() => Brep.TryConvertBrep(surface))).Map(static brep => Seq<GeometryBase>(brep))
                : IO.pure(Seq(shape))));
}
