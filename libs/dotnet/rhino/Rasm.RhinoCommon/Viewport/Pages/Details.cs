using Rasm.Drafting;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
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

[SmartEnum]
public sealed partial class FrameAlignment {
    public static readonly FrameAlignment Start = new(0d);
    public static readonly FrameAlignment Center = new(0.5d);
    public static readonly FrameAlignment End = new(1d);

    private readonly double _fraction;

    internal Vector3d Shift(BoundingBox frame, BoundingBox target, FrameAlignment? down = null) {
        double y = (down ?? this)._fraction;
        return (target.PointAt(_fraction, y, 0d) - frame.PointAt(_fraction, y, 0d)) with { Z = 0d };
    }
}

[SmartEnum]
public sealed partial class PaperAxis {
    public static readonly PaperAxis Horizontal = new(Vector3d.XAxis);
    public static readonly PaperAxis Vertical = new(Vector3d.YAxis);

    private readonly Vector3d _direction;

    internal Vector3d Along(Vector3d offset) => _direction * (offset * _direction);
}

public closed record FrameArrangement {
    public sealed record Grid(Seq<Seq<Guid>> Rows, FrameAlignment Across, FrameAlignment Down) : FrameArrangement {
        public Vector2d Gutter { get; init; }
    }

    public sealed record Align(Seq<Guid> Ids, PaperAxis Axis, FrameAlignment Alignment) : FrameArrangement;

    public sealed record Distribute(Seq<Guid> Ids, PaperAxis Axis) : FrameArrangement;

    public Seq<Guid> Members
        => this switch {
            Grid { Rows: var rows } => rows.Flatten(),
            Align { Ids: var ids } => ids,
            Distribute { Ids: var ids } => ids,
        };

    public Seq<(Guid Id, Vector3d Offset)> Offsets(BoundingBox region, HashMap<Guid, BoundingBox> frames)
        => this switch {
            Grid { Rows: var rows, Across: var across, Down: var down, Gutter: var gutter } => Cells(region, rows, gutter)
                .Choose(cell => frames.Find(cell.Item).Map(frame => (Id: cell.Item, Offset: across.Shift(frame, cell.Cell, down)))),
            Align { Ids: var ids, Axis: var axis, Alignment: var alignment } =>
                ids.Choose(id => frames.Find(id).Map(frame => (Id: id, Offset: axis.Along(alignment.Shift(frame, region))))),
            Distribute { Ids: var ids, Axis: var axis } => Spaced(axis.Along(region.Diagonal), ids.Choose(id => frames.Find(id)
                .Map(frame => (Id: id, Origin: axis.Along(region.Min - frame.Min), Width: axis.Along(frame.Diagonal)))).Strict()),
        };

    public static BoundingBox Field(SheetBounds field, LengthUnit page)
        => new(Quantities.As(field.Left, page), Quantities.As(field.Bottom, page), 0d, Quantities.As(field.Right, page), Quantities.As(field.Top, page), 0d);

    public static BoundingBox Clear(BoundingBox field, BoundingBox keepOut)
        => BoundingBox.Intersection(field, new BoundingBox(keepOut.Min.X, keepOut.Min.Y, field.Min.Z, keepOut.Max.X, keepOut.Max.Y, field.Max.Z)) switch {
            { IsValid: true } overlap => toSeq(PaperAxis.Items)
                .Bind(axis => Seq(
                    new BoundingBox(field.Min, field.Max - axis.Along(field.Max - overlap.Min)),
                    new BoundingBox(field.Min + axis.Along(overlap.Max - field.Min), field.Max)))
                .MaxBy(static box => box.Diagonal.X * box.Diagonal.Y),
            _ => field,
        };

    public static Seq<(TItem Item, BoundingBox Cell)> Cells<TItem>(BoundingBox region, Seq<Seq<TItem>> rows, Vector2d gutter = default)
        => rows.Map((row, y) => row.Map((item, x) => {
            double dx = (region.Diagonal.X + gutter.X) / row.Count;
            double dy = (region.Diagonal.Y + gutter.Y) / rows.Count;
            double left = region.Min.X + x * dx;
            double top = region.Max.Y - y * dy;
            return (Item: item, Cell: new BoundingBox(left, top - dy + gutter.Y, region.Min.Z, left + dx - gutter.X, top, region.Max.Z));
        })).Flatten();

    internal Fin<Unit> Validate(BoundingBox region)
        => Fault.Unless(region.IsValid && region.Diagonal is { X: > 0d, Y: > 0d }, RhinoReason.OutOfRange, region)
            .Bind(_ => this switch {
                Grid { Rows: var rows, Gutter: var gutter } => Fault.Unless(
                    gutter.IsValid && gutter.X >= 0d && gutter.Y >= 0d
                    && (rows.Count - 1d) * gutter.Y < region.Diagonal.Y
                    && rows.ForAll(row => (row.Count - 1d) * gutter.X < region.Diagonal.X), RhinoReason.OutOfRange, gutter),
                Align or Distribute => unit,
            });

    private static Seq<(Guid Id, Vector3d Offset)> Spaced(Vector3d extent, Seq<(Guid Id, Vector3d Origin, Vector3d Width)> rows) {
        Vector3d gap = rows.Fold(extent, static (free, row) => free - row.Width) / (rows.Count + 1d);
        return rows.Zip(rows.Scan(gap, (start, row) => start + row.Width + gap), static (row, start) => (row.Id, Offset: row.Origin + start));
    }
}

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

public sealed record DetailHatch(Guid Object, HatchPattern Pattern, Option<PlotWeight> SectionPen, bool FollowsPaper);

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

    public static IO<Seq<DetailHatch>> Hatches(RhinoDoc doc, Guid detail) => Seen(doc, detail).Map(static seen => seen.Hatches);

    internal static IO<(Seq<DetailHatch> Hatches, Seq<string> SectionStyles)> Seen(RhinoDoc doc, Guid detail)
        => (from found in ObjectTarget.Resolve<DetailViewObject, DetailView>(doc, detail)
            let viewport = found.Geometry.Viewport.Id
            from pieces in IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                SpaceFilter = ActiveSpace.ModelSpace, ViewportFilter = found.Object.Viewport, ObjectTypeFilter = ObjectType.Hatch | ObjectType.InstanceReference,
                LockedObjects = true, ReferenceObjects = true,
            }))).Bind(static rows => Instances.Placed(rows))
            let drawn = pieces.Filter(piece => piece.Shows(viewport))
                .Choose(static piece => Optional(piece.Object.Geometry as Hatch).Map(hatch => (piece.Owner.Id, hatch.PatternIndex, SectionPen: Option<PlotWeight>.None)))
            from planes in IO.lift(() => Cutting(doc, found.Object).Map(static plane => plane.Id).Strict())
            from cut in planes.IsEmpty
                ? IO.pure(Seq<(PlacedObject Piece, ClippingPlaneObject Plane, Seq<Brep> Fills, ResolvedStyle Style)>())
                : ClippingPlanes.FillsStyled(doc, new ObjectTarget.Ids(planes), viewport)
            let worn = cut.Filter(static row => row.Style.Visible).Strict()
            let filled = worn.Map(static row =>
                (Id: row.Piece.Owner.Id, PatternIndex: row.Style.Section.HatchIndex, SectionPen: Some(PlotWeight.FromHost(row.Style.Section.HatchPatternPlotWeightMillimeters))))
            select ((drawn + filled).Distinct().Choose(row => Optional(doc.HatchPatterns.FindIndex(row.PatternIndex))
                .Map(pattern => new DetailHatch(row.Id, pattern, row.SectionPen, FollowsPaper(doc, pattern)))).Strict(),
                worn.Map(static row => row.Style.Section.Name).Distinct().Strict())).Bracket().OnMainThread;

    internal static Seq<ClippingPlaneObject> Cutting(RhinoDoc doc, DetailViewObject detail)
        => detail.Viewport.DisplayMode is { DisplayAttributes.UseSectionStyles: true }
            ? Conversions.Rows(doc.Objects.FindClippingPlanesForViewport(detail.Viewport, includeHidden: true))
            : [];

    private static bool FollowsPaper(RhinoDoc doc, HatchPattern pattern)
        => pattern is { FillType: HatchPatternFillType.Lines, AlwaysModelDistances: false }
            && (doc.ModelSpaceHatchScalingEnabled || (pattern.PatternUnitSystem is not Rhino.UnitSystem.None && doc.ModelUnits != doc.PageUnits));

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
        => Calls.Of(() => page.Document).Bind(doc => Commits.Write(doc,
            from area in IO.lift(() => frame.IfRight(static boundary => boundary.GetBoundingBox(accurate: true)))
            from valid in IO.lift(Fault.Unless(area.IsValid && area.Diagonal is { X: > 0d, Y: > 0d }, RhinoReason.OutOfRange, area))
            from detail in Calls.Of(() => page.AddDetailView(title, new Point2d(area.Min), new Point2d(area.Max), projection))
            from fitted in fit.Traverse(shown => CameraView.Fit(doc, (ViewportTarget)detail.Id, shown, new Redraw.Silent())).As()
            from configured in Written(doc, detail.Id, state.IfNone(static () => new DetailState()), frame.ToOption())
            select detail.Id, new Redraw.AllViews())).OnMainThread;

    public static IO<Unit> Write(RhinoDoc doc, Guid detail, DetailState wanted, Option<NurbsCurve> boundary = default)
        => Commits.Write(doc, Written(doc, detail, wanted, boundary), new Redraw.AllViews()).Map(unit);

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
                Step.Set(static (ObjectAttributes attributes) => attributes.Name, name)], ObjectModes.Ignored)).As()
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
            from moved in offsets.IsEmpty ? IO.pure(Seq<Guid>()) : Commits.Write(doc,
                offsets.MapM(row => Moved(found[row.Id].Object, found[row.Id].Geometry, row.Offset * millimeters)), new Redraw.AllViews())
            select moved).OnMainThread;

    private static IO<Guid> Moved(DetailViewObject detail, DetailView geometry, Vector3d offset)
        => from shifted in use(Calls.Of(() => geometry.Boundary))
           from valid in Calls.Accepted(() => shifted.Transform(Transform.Translation(offset)))
           from assigned in IO.lift(() => { geometry.Boundary = shifted; })
           from committed in Calls.Accepted(detail.CommitChanges)
           select detail.Id;
}
