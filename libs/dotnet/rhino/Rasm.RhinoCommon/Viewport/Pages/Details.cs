using Rasm.Drafting;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using UnitsNet;

namespace Rasm.RhinoCommon.Viewport.Pages;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DetailState(
    Option<string> Name = default, Option<DrawingScale> Scale = default, Option<bool> ProjectionLocked = default, Option<bool> Active = default,
    Option<HashMap<Guid, bool>> Layers = default) {
    public DetailState Except(DetailState held)
        => new(Name.Filter(name => held.Name != name), Scale.Filter(scale => held.Scale != scale),
            ProjectionLocked.Filter(locked => held.ProjectionLocked != locked), Active.Filter(active => held.Active != active),
            Layers.Map(layers => layers.Filter((layer, visible) => held.Layers.Bind(stored => stored.Find(layer)).IfNone(noneValue: true) != visible))
                .Filter(static layers => !layers.IsEmpty));
}

public closed record DetailSource {
    public sealed record Page(RhinoPageView View) : DetailSource;

    public sealed record Archived(File3dm Model, Guid Layout) : DetailSource;
}

public sealed record DetailReading(Guid Id, DetailState State, NurbsCurve Boundary, ViewportInfo Viewport);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Details {

    // --- [READS]

    public static IO<Seq<DetailReading>> Read(DetailSource source)
        => source switch {
            DetailSource.Page { View: var page } => IO.lift(() => (Layers: Live(page.Document), Details: Conversions.Rows(page.GetDetailViews()), Active: page.ActiveDetailId))
                .Bind(found => found.Details.MapM(detail => IO.lift(Conversions.Required(detail.DetailGeometry, subject: detail.Id))
                    .Bind(geometry => Reading(detail.Id, geometry, detail.Attributes, Some(detail.Id == found.Active), found.Layers,
                        page.Document.PageUnits, use(() => detail.Id == found.Active
                            ? new ViewportInfo(page.ActiveViewport) : new ViewportInfo(geometry.Viewport)))))).OnMainThread,
            DetailSource.Archived { Model: var model, Layout: var page } => IO.lift(() => (
                    Layers: Conversions.Rows(model.AllLayers).Filter(static layer => !layer.IsDeleted).Strict(),
                    Details: Conversions.Rows(model.Objects).Choose(row => row switch {
                        { Geometry: DetailView geometry, Attributes: { Space: ActiveSpace.PageSpace } attributes } when attributes.ViewportId == page =>
                            Some((row.Id, Geometry: geometry, Attributes: attributes)),
                        _ => None,
                    }).Strict()))
                .Bind(found => found.Details.MapM(detail => Reading(detail.Id, detail.Geometry, detail.Attributes, None, found.Layers,
                    model.Settings.PageUnits, use(() => new ViewportInfo(detail.Geometry.Viewport))))),
        };

    private static IO<DetailReading> Reading(Guid id, DetailView geometry, ObjectAttributes attributes, Option<bool> active, Seq<Layer> layers, LengthUnit page,
        IO<ViewportInfo> projection)
        => from state in IO.lift(State(geometry, attributes, active))
           from boundary in use(Calls.Of(() => geometry.Boundary))
           from scaled in Calls.Accepted(() => boundary.Transform(Transform.Scale(Point3d.Origin, LengthUnit.Scale(in LengthUnit.Millimeters, in page))))
           from viewport in projection
           let hidden = Hidden(layers, viewport.Id)
           select new DetailReading(id, state with { Layers = Some(hidden) }, boundary, viewport);

    private static Fin<DetailState> State(DetailView geometry, ObjectAttributes attributes, Option<bool> active)
        => Optional(geometry.PageToModelRatio).Filter(static ratio => ratio is not 0d)
            .Traverse(DrawingScale.Observed).As()
            .Map(scale => new DetailState(Conversions.Present(attributes.Name), scale, geometry.IsProjectionLocked, active));

    private static Seq<Layer> Live(RhinoDoc doc) => Conversions.Rows(doc.Layers).Filter(static layer => !layer.IsDeleted).Strict();

    private static HashMap<Guid, bool> Hidden(Seq<Layer> layers, Guid viewport) => toHashMap(layers.Filter(layer => !layer.PerViewportIsVisible(viewport)).Map(static layer => (layer.Id, false)));

    // --- [WRITES]

    public static IO<Guid> Add(RhinoPageView page, string title, BoundingBox frame, DefinedViewportProjection projection,
        Option<DetailState> state = default, Option<CameraFit> fit = default)
        => Add(page, title, IO.pure(frame), projection, state, None, fit);

    public static IO<Guid> Add(RhinoPageView page, string title, NurbsCurve boundary, DefinedViewportProjection projection,
        Option<DetailState> state = default, Option<CameraFit> fit = default)
        => Add(page, title, IO.lift(() => boundary.GetBoundingBox(accurate: true)), projection, state, Some(boundary), fit);

    private static IO<Guid> Add(RhinoPageView page, string title, IO<BoundingBox> frame, DefinedViewportProjection projection,
        Option<DetailState> state, Option<NurbsCurve> boundary, Option<CameraFit> fit)
        => Calls.Of(() => page.Document).Bind(doc => Commits.Commit(doc, nameof(Add),
            from area in frame
            from detail in Added(page, title, area, projection)
            let target = new ViewportSet.One(new ViewportTarget.Detail(detail.Id, page.MainViewport.Id))
            let fitting = fit.Match(Some: camera => camera.Apply(doc, target, new Redraw.Silent()).Map(unit), None: () => unitIO)
            from configured in (fitting >> Written(doc, detail.Id, state.IfNone(static () => new DetailState()), boundary))
                | @catch(error => Calls.Accepted(() => doc.Objects.Delete(detail.Id, quiet: true))
                    .MapFail(failed => Error.Many(error, failed)) >> IO.fail<Unit>(error))
            select detail.Id)).Map(static written => written.Value).OnMainThread;

    private static IO<DetailViewObject> Added(RhinoPageView page, string title, BoundingBox frame, DefinedViewportProjection projection)
        => IO.lift(Fault.Unless(frame.IsValid && frame.Diagonal is { X: > 0d, Y: > 0d }, RhinoReason.OutOfRange, frame))
            .Bind(_ => Calls.Of(() => page.AddDetailView(title, new Point2d(frame.Min), new Point2d(frame.Max), projection)));

    public static IO<Unit> Write(RhinoDoc doc, Guid detail, DetailState wanted, Option<NurbsCurve> boundary = default)
        => Commits.Commit(doc, nameof(Write), Written(doc, detail, wanted, boundary)).Map(unit);

    private static IO<Unit> Written(RhinoDoc doc, Guid detail, DetailState wanted, Option<NurbsCurve> boundary)
        => (from found in ObjectTarget.Resolve<DetailViewObject, DetailView>(doc, detail)
            from held in IO.lift(() => State(found.Geometry, found.Object.Attributes, Some(found.Object.IsActive)))
            let change = (wanted with { Layers = None }).Except(held)
            let viewport = found.Geometry.Viewport.Id
            let page = Optional(found.Object.ParentPageView).ToFin(Fault.Of(RhinoReason.Missing, detail))
            from parallel in IO.lift(Fault.Unless(change.Scale.IsNone || found.Geometry.IsParallelProjection, RhinoReason.Unsupported, detail))
            from layers in wanted.Layers.Traverse(edits => toSeq(edits.AsIterable()).MapM(row =>
                Layers.Table.Find(doc, new ComponentRef<Layer>.ById(row.Key)).Map(layer => (Layer: layer, Visible: row.Value)))).As()
            from shaped in boundary.Traverse(outline => Shaped(doc, found.Geometry, outline)).As()
            from scaled in change.Scale.Traverse(scale => Calls.Accepted(() => {
                LengthUnit page = doc.PageUnits;
                LengthUnit model = doc.ModelUnits;
                return found.Geometry.SetScale(Quantities.As(scale.ToModel(Quantities.From(1d, page)), model), model, 1d, page);
            })).As()
            from locked in change.ProjectionLocked.Traverse(value => IO.lift(() => ignore(found.Geometry.IsProjectionLocked = value))).As()
            from committed in when(boundary.IsSome || change.Scale.IsSome || change.ProjectionLocked.IsSome, Calls.Accepted(found.Object.CommitChanges)).As()
            from layered in layers.IfNone([]).Filter(row => row.Layer.PerViewportIsVisible(viewport) != row.Visible)
                .MapM(row => Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ById(row.Layer.Id)), [
                Step.Set<Layer, bool>(layer => layer.PerViewportIsVisible(viewport), (layer, visible) => layer.SetPerViewportVisible(viewport, visible), row.Visible)]))
            from named in change.Name.Traverse(name => ObjectEdits.Attributes(doc, new ObjectTarget.Ids([detail]), _ => [
                Step.Set<ObjectAttributes, string>(static attributes => attributes.Name, static (attributes, value) => attributes.Name = value, name)], ObjectModes.Ignored)).As()
            from activated in change.Active.Traverse(active => IO.lift(page).Bind(parent => Viewports.Activate(parent, Conversions.Present(active, detail)))).As()
            select unit).Bracket().OnMainThread;

    private static IO<Unit> Shaped(RhinoDoc doc, DetailView geometry, NurbsCurve boundary)
        => from valid in IO.lift(() => Fault.Unless(boundary.IsValid && boundary.IsClosed && boundary.IsInPlane(Plane.WorldXY, doc.PageAbsoluteTolerance),
               RhinoReason.Invalid, boundary))
           from copy in use(() => new NurbsCurve(boundary))
           from scaled in Calls.Accepted(() => copy.Transform(Transform.Scale(Point3d.Origin, LengthUnit.Scale(doc.PageUnits, in LengthUnit.Millimeters))))
           from planar in Calls.Accepted(() => copy.Transform(Transform.PlanarProjection(Plane.WorldXY)))
           from assigned in IO.lift(() => { geometry.Boundary = copy; })
           select assigned;

    public static IO<Seq<Guid>> Arrange(RhinoDoc doc, BoundingBox region, FrameArrangement arrangement)
        => (from valid in IO.lift(arrangement.Validate(region))
            from ids in IO.lift(Conversions.Unique(arrangement.Members, identity))
            from rows in ids.MapM(id => ObjectTarget.Resolve<DetailViewObject, DetailView>(doc, id))
            let pages = rows.Map(static row => row.Object.Attributes.ViewportId).Distinct()
            from local in IO.lift(Fault.Unless(pages.Count <= 1, RhinoReason.Mismatched, pages))
            let found = toHashMap(rows.Map(static row => (row.Object.Id, row)))
            let millimeters = LengthUnit.Scale(doc.PageUnits, in LengthUnit.Millimeters)
            from scale in IO.lift(Fault.Unless(millimeters is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, doc.PageUnits))
            let bounds = found.Map(static row => row.Geometry.GetBoundingBox(accurate: true))
            from measured in IO.lift(Fault.Unless(bounds.Values.All(static box => box.IsValid), RhinoReason.Invalid, ids))
            let frames = bounds.Map(box => new BoundingBox(box.Min / millimeters, box.Max / millimeters))
            let offsets = arrangement.Offsets(region, frames).Filter(static row => !row.Offset.IsZero)
            from moved in offsets.IsEmpty ? IO.pure(Seq<Guid>()) : Commits.Commit(doc, nameof(Arrange),
                EditTransaction.Run(transaction => offsets.MapM(row => Moved(doc, transaction, found[row.Id].Object, found[row.Id].Geometry, row.Offset * millimeters))))
                .Map(static written => written.Value)
            select moved).OnMainThread;

    private static IO<Guid> Moved(RhinoDoc doc, EditTransaction transaction, DetailViewObject detail, DetailView geometry, Vector3d offset)
        => from original in use(Calls.Of(() => geometry.Boundary))
           from shifted in use(() => new NurbsCurve(original))
           from valid in Calls.Accepted(() => shifted.Transform(Transform.Translation(offset)))
           from committed in transaction.Apply(Boundary(detail, geometry, shifted), _ =>
               ObjectTarget.Resolve<DetailViewObject, DetailView>(doc, detail.Id)
                   .Bind(row => Boundary(row.Object, row.Geometry, original)))
           select detail.Id;

    private static IO<Unit> Boundary(DetailViewObject detail, DetailView geometry, NurbsCurve boundary)
        => IO.lift(() => { geometry.Boundary = boundary; }) >> Calls.Accepted(detail.CommitChanges);
}
