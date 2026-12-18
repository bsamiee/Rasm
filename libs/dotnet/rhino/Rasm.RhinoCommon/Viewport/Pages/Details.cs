using Rasm.Drafting;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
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
            DetailSource.Page { View: var page } => IO.lift(() => (Layers: Live(page.Document), Details: Conversions.Rows(page.GetDetailViews())))
                .Bind(found => found.Details.MapM(detail => IO.lift(Conversions.Required(detail.DetailGeometry, subject: detail.Id))
                    .Bind(geometry => Reading(detail.Id, geometry, detail.Attributes, Some(detail.IsActive), found.Layers, page.Document.PageUnits)))),
            DetailSource.Archived { Model: var model, Layout: var page } => IO.lift(() => (
                    Layers: Conversions.Rows(model.AllLayers).Filter(static layer => !layer.IsDeleted).Strict(),
                    Details: Conversions.Rows(model.Objects).Choose(row => row switch {
                        { Geometry: DetailView geometry, Attributes: { Space: ActiveSpace.PageSpace } attributes } when attributes.ViewportId == page =>
                            Some((row.Id, Geometry: geometry, Attributes: attributes)),
                        _ => None,
                    }).Strict()))
                .Bind(found => found.Details.MapM(detail => Reading(detail.Id, detail.Geometry, detail.Attributes, None, found.Layers, model.Settings.PageUnits))),
        };

    private static IO<DetailReading> Reading(Guid id, DetailView geometry, ObjectAttributes attributes, Option<bool> active, Seq<Layer> layers, LengthUnit page)
        => from state in IO.lift(State(geometry, attributes, active))
           from boundary in use(Calls.Of(() => geometry.Boundary))
           from scaled in Calls.Accepted(() => boundary.Transform(Transform.Scale(Point3d.Origin, LengthUnit.Scale(in LengthUnit.Millimeters, in page))))
           let projection = geometry.Viewport
           let hidden = Hidden(layers, projection.Id)
           from viewport in use(() => new ViewportInfo(projection))
           select new DetailReading(id, state with { Layers = Some(hidden) }, boundary, viewport);

    private static Fin<DetailState> State(DetailView geometry, ObjectAttributes attributes, Option<bool> active)
        => Optional(geometry.PageToModelRatio).Filter(static ratio => ratio > 0d)
            .Traverse(static ratio => DrawingScale.Validated(ratio < 1d ? QuantityValue.Inverse(1d / ratio) : ratio)).As()
            .Map(scale => new DetailState(Conversions.Present(attributes.Name), scale, geometry.IsProjectionLocked, active));

    private static Seq<Layer> Live(RhinoDoc doc) => Conversions.Rows(doc.Layers).Filter(static layer => !layer.IsDeleted).Strict();

    private static HashMap<Guid, bool> Hidden(Seq<Layer> layers, Guid viewport) => toHashMap(layers.Filter(layer => !layer.PerViewportIsVisible(viewport)).Map(static layer => (layer.Id, false)));

    // --- [WRITES]

    public static IO<Guid> Add(RhinoPageView page, string title, BoundingBox frame, DefinedViewportProjection projection)
        => Added(page, title, frame, projection).Map(static detail => detail.Id).OnMainThread;

    public static IO<Guid> Add(RhinoPageView page, string title, NurbsCurve boundary, DefinedViewportProjection projection)
        => (from frame in IO.lift(() => {
            BoundingBox box = boundary.GetBoundingBox(accurate: true);
            return Fault.Unless(boundary.IsClosed && box is { Min.Z: 0d, Max.Z: 0d }, RhinoReason.Invalid, boundary).Map(_ => box);
        })
            from stored in use(() => new NurbsCurve(boundary))
            from scaled in Calls.Accepted(() => stored.Transform(Transform.Scale(Point3d.Origin, LengthUnit.Scale(page.Document.PageUnits, in LengthUnit.Millimeters))))
            from detail in Added(page, title, frame, projection)
            from shaped in (from geometry in Calls.Of(() => detail.DetailGeometry)
                            from assigned in IO.lift(() => ignore(geometry.Boundary = stored))
                            from committed in Calls.Accepted(detail.CommitChanges)
                            select committed)
                | @catch(error => Calls.Accepted(() => page.Document.Objects.Delete(detail, quiet: true)).MapFail(failed => Error.Many(error, failed)) >> IO.fail<Unit>(error))
            select detail.Id).Bracket().OnMainThread;

    private static IO<DetailViewObject> Added(RhinoPageView page, string title, BoundingBox frame, DefinedViewportProjection projection)
        => IO.lift(Fault.Unless(frame.IsValid && frame.Diagonal is { X: > 0d, Y: > 0d }, RhinoReason.OutOfRange, frame))
            .Bind(_ => Calls.Of(() => page.AddDetailView(title, new Point2d(frame.Min), new Point2d(frame.Max), projection)));

    public static IO<Unit> Write(RhinoDoc doc, Guid detail, DetailState wanted)
        => from found in ObjectTarget.Resolve<DetailViewObject, DetailView>(doc, detail)
           from held in IO.lift(() => State(found.Geometry, found.Object.Attributes, Some(found.Object.IsActive)))
           let change = (wanted with { Layers = None }).Except(held)
           let viewport = found.Geometry.Viewport.Id
           from scaled in change.Scale.Traverse(scale => Calls.Accepted(() => {
               LengthUnit page = doc.PageUnits;
               LengthUnit model = doc.ModelUnits;
               return found.Geometry.SetScale(Quantities.As(scale.ToModel(Quantities.From(1d, page)), model), model, 1d, page);
           })).As()
           from locked in change.ProjectionLocked.Traverse(value => IO.lift(() => ignore(found.Geometry.IsProjectionLocked = value))).As()
           from committed in when(change.Scale.IsSome || change.ProjectionLocked.IsSome, Calls.Accepted(found.Object.CommitChanges)).As()
           from layered in wanted.Layers.Traverse(edits => toSeq(edits.AsIterable())
               .MapM(row => Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ById(row.Key)), [
               Step.Set<Layer, bool>(layer => layer.PerViewportIsVisible(viewport), (layer, visible) => layer.SetPerViewportVisible(viewport, visible), row.Value)]))).As()
           from named in change.Name.Traverse(name => ObjectEdits.Attributes(doc, new ObjectTarget.Ids([detail]), _ => [
               Step.Set<ObjectAttributes, string>(static attributes => attributes.Name, static (attributes, value) => attributes.Name = value, name)], ObjectModes.Ignored)).As()
           from activated in change.Active.Traverse(active => Calls.Of(() => found.Object.ParentPageView)
               .Bind(page => Viewports.Activate(page, Conversions.Present(active, detail)))).As()
           select unit;

    public static IO<Seq<Guid>> Arrange(RhinoDoc doc, BoundingBox region, FrameArrangement arrangement)
        => from valid in IO.lift(Fault.Unless(region.IsValid && region.Diagonal is { X: > 0d, Y: > 0d }, RhinoReason.OutOfRange, region))
           from ids in IO.lift(Conversions.Unique(arrangement.Members, identity))
           from found in ids.MapM(id => ObjectTarget.Resolve<DetailViewObject, DetailView>(doc, id)).Map(static rows => toHashMap(rows.Map(static row => (row.Object.Id, row))))
           from moved in IO.lift(() => Calls.Each(
               arrangement.Offsets(region, found.Map(static row => row.Geometry.GetBoundingBox(accurate: true))).Filter(static row => !row.Offset.IsZero), (row, index) =>
                   Fault.Unless(doc.Objects.Transform(found[row.Id].Object, Transform.Translation(row.Offset), deleteOriginal: true) != Guid.Empty,
                       RhinoReason.Declined, row.Id, index)
                       .Map(_ => row.Id)))
           select moved;
}
