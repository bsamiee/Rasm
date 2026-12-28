using Rasm.Drafting.Scales;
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

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DetailState(
    Option<string> Name = default, Option<DrawingScale> Scale = default, Option<bool> ProjectionLocked = default, Option<bool> Active = default,
    Option<HashMap<Guid, LayerViewportOverride>> Layers = default) {
    public DetailState Except(DetailState held)
        => new(Name.Filter(name => held.Name != name), Scale.Filter(scale => held.Scale != scale),
            ProjectionLocked.Filter(locked => held.ProjectionLocked != locked), Active.Filter(active => held.Active != active),
            Layers.Map(layers => layers.Map((layer, style) => Details.Except(style, held.Layers.Bind(stored => stored.Find(layer))
                .IfNone(static () => new LayerViewportOverride(Visible: true, PersistentVisibility: true)))).Filter(Details.States)).Filter(static layers => !layers.IsEmpty));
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

    public static IO<Seq<HatchPattern>> PaperPatterns(RhinoDoc doc, Guid detail)
        => (from found in ObjectTarget.Resolve<DetailViewObject, DetailView>(doc, detail)
            from patterns in IO.lift(() => {
                Guid viewport = found.Geometry.Viewport.Id;
                ObjectEnumeratorSettings hatches = new() {
                    SpaceFilter = ActiveSpace.ModelSpace, ViewportFilter = found.Object.Viewport, ObjectTypeFilter = ObjectType.Hatch, LockedObjects = true, ReferenceObjects = true,
                };
                return doc.ModelSpaceHatchScalingEnabled
                    ? Conversions.Rows(doc.Objects.GetObjectList(hatches))
                        .Filter(row => doc.Layers[row.Attributes.LayerIndex].PerViewportIsVisible(viewport))
                        .Choose(static row => row.Geometry is Hatch hatch ? Some(hatch.PatternIndex) : None).Distinct()
                        .Map(index => doc.HatchPatterns[index])
                        .Filter(static pattern => pattern is { FillType: HatchPatternFillType.Lines, AlwaysModelDistances: false }).Strict()
                    : Seq<HatchPattern>();
            })
            select patterns).OnMainThread;

    private static IO<DetailReading> Reading(Guid id, DetailView geometry, ObjectAttributes attributes, Option<bool> active, Seq<Layer> layers, LengthUnit page,
        IO<ViewportInfo> projection)
        => from state in IO.lift(State(geometry, attributes, active))
           from boundary in use(Calls.Of(() => geometry.Boundary))
           from scaled in Calls.Accepted(() => boundary.Transform(Transform.Scale(Point3d.Origin, LengthUnit.Scale(in LengthUnit.Millimeters, in page))))
           from viewport in projection
           let styles = toHashMap(layers.Map(layer => (layer.Id, Except(Shown(layer, viewport.Id), new LayerViewportOverride(
               layer.Color, layer.PlotColor, PlotWeight.FromHost(layer.PlotWeight), Visible: true, PersistentVisibility: true, layer.PerViewportIsVisibleInNewDetails))))).Filter(States)
           select new DetailReading(id, state with { Layers = Some(styles) }, boundary, viewport);

    private static Fin<DetailState> State(DetailView geometry, ObjectAttributes attributes, Option<bool> active)
        => Optional(geometry.PageToModelRatio).Filter(static ratio => ratio is not 0d)
            .Traverse(DrawingScale.Observed).As()
            .Map(scale => new DetailState(Conversions.Present(attributes.Name), scale, geometry.IsProjectionLocked, active));

    private static Seq<Layer> Live(RhinoDoc doc) => Conversions.Rows(doc.Layers).Filter(static layer => !layer.IsDeleted).Strict();

    // --- [LAYERS]

    private static LayerViewportOverride Shown(Layer layer, Guid viewport)
        => new(layer.PerViewportColor(viewport), layer.PerViewportPlotColor(viewport), PlotWeight.FromHost(layer.PerViewportPlotWeight(viewport)),
            layer.PerViewportIsVisible(viewport), layer.PerViewportPersistentVisibility(viewport), layer.PerViewportIsVisibleInNewDetails);

    internal static LayerViewportOverride Except(LayerViewportOverride wanted, LayerViewportOverride held) {
        return new(Unheld(wanted.Color, held.Color), Unheld(wanted.PlotColor, held.PlotColor), Unheld(wanted.PlotWeight, held.PlotWeight),
            Unheld(wanted.Visible, held.Visible), Unheld(wanted.PersistentVisibility, held.PersistentVisibility), Unheld(wanted.VisibleInNewDetails, held.VisibleInNewDetails));

        static Option<T> Unheld<T>(Option<T> stated, Option<T> current) => stated.Filter(value => !current.Exists(other => Conversions.Same(other, value)));
    }

    internal static bool States(LayerViewportOverride style) => style != new LayerViewportOverride();

    // --- [WRITES]

    public static IO<Guid> Add(RhinoPageView page, string title, Either<BoundingBox, NurbsCurve> frame, DefinedViewportProjection projection,
        Option<DetailState> state = default, Option<CameraFit> fit = default)
        => Calls.Of(() => page.Document).Bind(doc => Commits.Commit(doc, nameof(Add), EditTransaction.Run(transaction =>
            from area in IO.lift(() => frame.IfRight(static boundary => boundary.GetBoundingBox(accurate: true)))
            from valid in IO.lift(Fault.Unless(area.IsValid && area.Diagonal is { X: > 0d, Y: > 0d }, RhinoReason.OutOfRange, area))
            from detail in transaction.Apply(Calls.Of(() => page.AddDetailView(title, new Point2d(area.Min), new Point2d(area.Max), projection)),
                added => Calls.Accepted(() => doc.Objects.Delete(added.Id, quiet: true)))
            let target = new ViewportSet.One(new ViewportTarget.Detail(detail.Id, page.MainViewport.Id))
            from fitted in fit.Traverse(camera => camera.Apply(doc, target, new Redraw.Silent())).As()
            from configured in Written(doc, detail.Id, state.IfNone(static () => new DetailState()), frame.ToOption())
            select detail.Id))).Map(static written => written.Value).OnMainThread;

    public static IO<Unit> Write(RhinoDoc doc, Guid detail, DetailState wanted, Option<NurbsCurve> boundary = default)
        => Commits.Commit(doc, nameof(Write), Written(doc, detail, wanted, boundary)).Map(unit);

    private static IO<Unit> Written(RhinoDoc doc, Guid detail, DetailState wanted, Option<NurbsCurve> boundary)
        => (from found in ObjectTarget.Resolve<DetailViewObject, DetailView>(doc, detail)
            from held in IO.lift(() => State(found.Geometry, found.Object.Attributes, Some(found.Object.IsActive)))
            let change = (wanted with { Layers = None, ProjectionLocked = wanted.ProjectionLocked || wanted.Scale.Map(static _ => true) }).Except(held)
            let viewport = found.Geometry.Viewport.Id
            let page = Optional(found.Object.ParentPageView).ToFin(Fault.Of(RhinoReason.Missing, detail))
            from parallel in IO.lift(Fault.Unless(change.Scale.IsNone || found.Geometry.IsParallelProjection, RhinoReason.Unsupported, detail))
            from layers in wanted.Layers.Traverse(edits => toSeq(edits.AsIterable()).MapM(row =>
                Layers.Table.Find(doc, row.Key).Map(layer => (layer.Id, Style: Except(row.Value, Shown(layer, viewport)))))).As()
            from shaped in boundary.Traverse(outline => Shaped(doc, found.Geometry, outline)).As()
            from scaled in change.Scale.Traverse(scale => Calls.Accepted(() => {
                LengthUnit page = doc.PageUnits;
                LengthUnit model = doc.ModelUnits;
                return found.Geometry.SetScale(Quantities.As(scale.ToModel(Quantities.From(1d, page)), model), model, 1d, page);
            })).As()
            from locked in change.ProjectionLocked.Traverse(value => IO.lift(() => ignore(found.Geometry.IsProjectionLocked = value))).As()
            from committed in when(boundary.IsSome || change.Scale.IsSome || change.ProjectionLocked.IsSome, Calls.Accepted(found.Object.CommitChanges)).As()
            from layered in layers.IfNone([]).Filter(static row => States(row.Style)).MapM(row => Layers.Table.Put(doc, row.Id, [LayerSteps.InViewport(viewport, row.Style)]))
            from named in change.Name.Traverse(name => ObjectEdits.Attributes(doc, new ObjectTarget.Ids([detail]), _ => [
                Step.Set<ObjectAttributes, string>(static attributes => attributes.Name, static (attributes, value) => attributes.Name = value, name)], ObjectModes.Ignored)).As()
            from activated in change.Active.Traverse(active => IO.lift(page).Bind(parent => Viewports.Activate(parent, Conversions.Present(active, detail)))).As()
            select unit).Bracket().OnMainThread;

    private static IO<Unit> Shaped(RhinoDoc doc, DetailView geometry, NurbsCurve boundary)
        => from valid in IO.lift(() => Fault.Unless(boundary.IsValid && boundary.IsClosed && boundary.IsInPlane(Plane.WorldXY, doc.PageAbsoluteTolerance),
               RhinoReason.Invalid, boundary))
           from copy in use(() => new NurbsCurve(boundary))
           let scale = Transform.Scale(Point3d.Origin, LengthUnit.Scale(doc.PageUnits, in LengthUnit.Millimeters))
           from planar in Calls.Accepted(() => copy.Transform(scale * Transform.PlanarProjection(Plane.WorldXY)))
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
