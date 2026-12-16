using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class OverlayHost<TState> where TState : notnull {

    // --- [STATE]

    private static readonly BoundingBox s_unit = new(-1d, -1d, -1d, 1d, 1d, 1d);
    private const int Samples = 64;

    private readonly WidgetSource<TState>.State _source;
    private readonly RhinoDoc _document;
    private readonly IO<(Widget Widget, WidgetState<TState> State)> _defined;
    private readonly Guid _group = Guid.NewGuid();
    private readonly Atom<(Widget Widget, Func<ThemeKey, Fin<Unicolour>> Palette)> _current;
    private readonly Atom<Option<WidgetPart>> _hovered = Atom(Option<WidgetPart>.None);
    private readonly Atom<Option<WidgetPart>> _pressed = Atom(Option<WidgetPart>.None);
    private readonly Atom<Seq<UserInterfaceObjectBase>> _objects = Atom(Seq<UserInterfaceObjectBase>());
    private readonly Atom<Seq<(GripUserInterfaceObject Grip, WidgetPart Part)>> _grips = Atom(Seq<(GripUserInterfaceObject Grip, WidgetPart Part)>());
    private readonly Atom<HashMap<DisplayImage, Lazy<Option<DisplayBitmap>>>> _bitmaps = Atom(HashMap<DisplayImage, Lazy<Option<DisplayBitmap>>>());

    private OverlayHost(WidgetSource<TState>.State source, RhinoDoc document, IO<(Widget Widget, WidgetState<TState> State)> defined, (Widget, Func<ThemeKey, Fin<Unicolour>>) first)
        => (_source, _document, _defined, _current) = (source, document, defined, Atom(first));

    private Widget Shown => _current.Value.Widget;

    private QuantityFormat Format => RhinoQuantities.Of(_document).Rescaled(LengthUnit.Scale(in LengthUnit.Meters, _document.ModelUnits));

    private CultureInfo Culture => Format.Culture;

    private ScalarScope Scope
        => ScalarScope.Resting((part, state) => (state == WidgetStyleState.Hover && _hovered.Value.Exists(held => ReferenceEquals(held.Identity, part.Identity)))
                || (state == WidgetStyleState.Pressed && _pressed.Value.Exists(held => ReferenceEquals(held.Identity, part.Identity)))
                || (state == WidgetStyleState.Disabled && !part.Enabled),
            KeyModifiers.None,
            ModelAidSettings.MousePickboxRadius);

    // --- [HOSTING]

    internal static IO<(ShownWidget Shown, IO<Unit> Refreshed)> Open(WidgetSource<TState>.State source, RhinoDoc document, IO<(Widget Widget, WidgetState<TState> State)> defined, WidgetNeeds needs)
        => from first in defined
           from palette in Paletted
           let host = new OverlayHost<TState>(source, document, defined, (first.Widget, palette))
           from added in host.Added
           from removed in Products.Released(host.Removed.Bind(_ => host.Disposed))
           select (new ShownWidget(IO.lift(() => host.Bounds), needs) {
               Targets = IO.lift(() => host.Shown.Targets(host.Scope)),
               Painted = pipeline => IO.lift(() => host.Paint(pipeline)),
               Pressed = (doc, line) => host.Hit(line).Match(Some: part => host.Run(doc, part), None: static () => unitIO),
           }, host.Refreshed);

    private static IO<Func<ThemeKey, Fin<Unicolour>>> Paletted
        => RhinoTheme.HostPalette.Map(static palette => (Func<ThemeKey, Fin<Unicolour>>)(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key))));

    private IO<Unit> Added
        => _source.Residence is Residence.Drawn
            ? unitIO
            : (from grips in IO.lift(() => Shown.Parts.Choose(part => Gripped(part).Map(grip => (Grip: grip, Part: part))).Strict())
               let objects = Seq<UserInterfaceObjectBase>(new PartControl(this) {
                   BoundToActiveView = _source.Residence is Residence.Overlay { View: ViewScope.Active },
                   DisplayOrder = 1,
               }) + grips.Map(static row => (UserInterfaceObjectBase)row.Grip)
               from gripped in _grips.SwapIO(_ => grips)
               from held in _objects.SwapIO(_ => objects)
               from registered in objects.Traverse(item => Products.Accepted(() => _source.Residence is Residence.Overlay { Document.IsNone: true }
                   ? item.RegisterForAllDocuments()
                   : _document.ViewUserInterface.Add(item, _group))).As()
               select unit).OnMainThread;

    private IO<Unit> Removed
        => IO.lift(() => _source.Residence is Residence.Overlay { Document.IsNone: true }
            ? _objects.Value.Iter(static item => item.Unregister())
            : ignore(_document.ViewUserInterface.RemoveByGroupId(_group))).OnMainThread;

    private IO<Unit> Disposed
        => IO.lift(() => toSeq(_bitmaps.Swap(static _ => []).Values).Filter(static held => held.IsValueCreated).Map(static held => held.Value).Somes().Iter(static bitmap => bitmap.Dispose()));

    internal IO<Unit> Refreshed
        => (from held in _defined
            from palette in Paletted
            from installed in _current.SwapIO(_ => (held.Widget, palette))
            from placed in _pressed.Value.IsSome
                ? IO.lift(() => _grips.Value.Iter(row => row.Grip.GripLocation = row.Part.Anchor(Scope)))
                : Removed.Bind(_ => Added)
            from redrawn in IO.lift(_document.Views.Redraw)
            select unit).OnMainThread;

    // --- [GRIPS]

    private Option<GripUserInterfaceObject> Gripped(WidgetPart part)
        => (part.Input switch {
            PartInput.Hold { Drag.Motions: [Motion.Translate { Axes: var axes, Plane: var plane }] } when axes == Axes.X || axes == Axes.Y || axes == Axes.Z
                => Some<GripUserInterfaceObject>(new AxisGrip(this, part, axes.Along(plane).Head.IfNone(plane.ZAxis))),
            PartInput.Hold { Drag.Motions: [Motion.Rotate rotate] } => Some<GripUserInterfaceObject>(new TurnGrip(this, part, rotate)),
            PartInput.Hold { Drag.Motions: [Motion.Along along] } => Some<GripUserInterfaceObject>(new PathGrip(this, part, along)),
            PartInput.Hold { Drag: { Motions: [Motion.Translate] } drag } => Some<GripUserInterfaceObject>(new FreeGrip(this, part, drag)),
            PartInput.Passive or PartInput.Press or PartInput.Choose or PartInput.Hold or PartInput.Enclose or PartInput.Carry => None,
        }).Map(grip => part.Primitives.Choose(static primitive => Optional(primitive as Primitive.Grip)).Head.Fold(grip, Dressed));

    private static GripUserInterfaceObject Dressed(GripUserInterfaceObject grip, Primitive.Grip spec) {
        spec.Marker.Iter(shape => grip.GripShape = shape);
        spec.Radius.Iter(radius => grip.GripRadius = radius);
        spec.Stroke.Iter(stroke => grip.GripStrokeWidth = stroke);
        grip.GripShapeRotationRadians = (float)spec.Rotation;
        _ = (grip, spec.Direction) switch {
            (DirectionGripUserInterfaceObject direction, { IsSome: true } marked) => marked.Iter(mark => {
                mark.Length.Iter(length => direction.DirectionLineLength = length);
                mark.Arrow.Iter(arrow => direction.ArrowShape = arrow);
                mark.ArrowRadius.Iter(radius => direction.ArrowRadius = radius);
                direction.OneWay = mark.OneWay;
                direction.GripPointVisible = mark.PointShown;
            }),
            _ => unit,
        };
        return grip;
    }

    private IO<Unit> Moved(WidgetPart part, Point3d to, EditPhase phase) => _source.Together(part.Moved(Scope, to, phase));

    // --- [INPUT]

    private Option<WidgetPart> Hit(Line line)
        => toSeq(Shown.Parts.Filter(static part => part.Input is not PartInput.Passive && part.Enabled)
                .Map(part => (Part: part, Distance: line.DistanceTo(part.Anchor(Scope), limitToFiniteSegment: false)))
                .Filter(static row => double.IsFinite(row.Distance))
                .OrderBy(static row => row.Distance))
            .Head
            .Map(static row => row.Part);

    private bool Over(MouseState mouse)
        => Shown.Parts.Filter(static part => part.Input is not PartInput.Passive && part.Enabled)
            .Find(part => mouse.IsMouseOver(part.Anchor(Scope)))
            .Map(part => ignore(_hovered.Swap(_ => Some(part))).Return(ignore(_source.Hovered.Swap(_ => part.Keyed))).Return(anything: true))
            .IfNone(noneValue: false);

    private Unit Left() => ignore(_hovered.Swap(static _ => None)).Return(ignore(_source.Hovered.Swap(static _ => None)));

    private IO<Unit> Run(RhinoDoc doc, WidgetPart part)
        => (from pressed in _pressed.SwapIO(_ => Some(part))
            let prompt = (part.Tooltip | part.Input.Held.Map(static bound => bound.Name)).IfNone(typeof(TState).Name)
            from ran in part.Input switch {
                PartInput.Press { Run: var edit } => edit.Ran(doc, None, part.Anchor(Scope)),
                PartInput.Choose { Of: var bound, Value: var value } => IO.lift(BoundComponents.For(bound).Bind(codec => codec.Written(bound, [value], EditPhase.Commit))).Bind(static write => write),
                PartInput.Hold => part.Held(Scope, PickMoment.Release, _source.Together).Map(request => Prompt.Of(prompt, request, pick => Moved(part, pick.Point, EditPhase.Commit)).Ask(doc)).IfNone(unitIO),
                PartInput.Enclose { Members: var members } => Prompt.Of(prompt, new WindowRequest(WindowShape.Rectangle), IO<Unit> (WindowPick pick) =>
                    pick.At.Match(
                        Left: static IO<Unit> (System.Drawing.Point _) => unitIO,
                        Right: IO<Unit> (Rectangle area) => pick.View.Map(view => Viewports.With(doc, view.Viewport, IO<Unit> (ViewportRef held) => members
                            .Map(member => (Member: member, Client: held.Viewport.WorldToClient(member.At.Value(Scope))))
                            .Filter(row => area.Contains(System.Drawing.Point.Round(new PointF((float)row.Client.X, (float)row.Client.Y))))
                            .Traverse(row => row.Member.Flag.Write(EditPhase.Commit, value: true)).As().Map(static _ => unit))).IfNone(unitIO))).Ask(doc),
                PartInput.Carry { Drop: var drop, Onto: var onto } => Prompt.Of(prompt, new ObjectRequest(onto), picked =>
                    picked.Head.Map(target => drop.Ran(doc, Some(target), target.SelectionPoint())).IfNone(unitIO)).Ask(doc),
                PartInput.Passive => unitIO,
            }
            select ran).Ensuring(_pressed.SwapIO(static _ => None).Map(static _ => unit));

    // --- [DRAWING]

    private BoundingBox Bounds
        => Shown.Parts.Fold(BoundingBox.Empty, (box, part) => BoundingBox.Union(box, part.Placed(Scope).Map(moved => new BoundingBox(part.Primitives.Bind(primitive => primitive.Positions).Map(place => moved * place.Value(Scope)))).IfFail(BoundingBox.Empty)));

    private Unit Paint(DisplayPipeline pipeline)
        => Shown.Parts.Filter(part => part.Shown.ForAll(shown => shown.Value(Scope) > 0d) && Revealed(part)).Iter(part => part.Placed(Scope).Iter(moved => {
            WidgetStyle style = Stated(part, WidgetStyleSheet.Base.Combine(Shown.StyleSheet)[part.Role, part.Series].Combine(part.Style));
            Color stroke = Colored(style.Stroke).IfNone(Color.Black);
            int width = (int)double.Max(1d, style.Width.Map(held => held.Value(Scope)).IfNone(1d) * style.WidthFactor.IfNone(1d));
            part.Primitives.Iter(primitive => Drawn(pipeline, moved, primitive, style, stroke, width));
        }));

    private bool Revealed(WidgetPart part)
        => WidgetStyleSheet.Base.Combine(Shown.StyleSheet)[part.Role, part.Series].Combine(part.Style).Reveal.Filter(static reveal => reveal != WidgetReveal.Always)
            .ForAll(reveal => (reveal == WidgetReveal.Held ? _pressed.Value : _hovered.Value | _pressed.Value)
                .Exists(held => ReferenceEquals(held.Group.IfNone(held).Identity, part.Group.IfNone(part).Identity)));

    private WidgetStyle Stated(WidgetPart part, WidgetStyle style)
        => toSeq(WidgetStyleState.Items).Filter(state => Scope.In(part, state)).Fold(style with { States = [] }, (held, state) => held.Combine(style.States.Find(state).IfNone(WidgetStyle.Empty)));

    private Option<Color> Colored(Option<WidgetPaint> paint)
        => paint.Bind(held => held switch {
            WidgetPaint.Fixed { Color: var binding } => _current.Value.Palette(RhinoTheme.ViewportBackground).Bind(ground => RhinoTheme.Resolved(binding, _current.Value.Palette, ground, 0d)).ToOption().Map(RhinoTheme.ToColor),
            WidgetPaint.Hsv hsv => Some(RhinoTheme.ToColor(new Unicolour(ColourSpace.Hsb, double.RadiansToDegrees(hsv.Hue.Value(Scope)), hsv.Saturation.Value(Scope), hsv.Value.Value(Scope), hsv.Alpha.Value(Scope)))),
            WidgetPaint.Ramp { At: var at, Stops: var stops } => (stops.Find(stop => stop.Position.Value(Scope) >= at.Value(Scope)) || stops.Last).Bind(stop => stop.Color.Match(Left: binding => Colored(Some<WidgetPaint>(binding)), Right: hsv => Colored(Some<WidgetPaint>(hsv)))),
            WidgetPaint.Shifted => None,
        });

    private Unit Drawn(DisplayPipeline pipeline, Transform moved, Primitive primitive, WidgetStyle style, Color stroke, int width)
        => primitive switch {
            Primitive.Geometry { Value: Curve curve } => Pushed(pipeline, moved, () => pipeline.DrawCurve(curve, stroke, width)),
            Primitive.Geometry { Value: Rhino.Geometry.Point point } => Dotted(pipeline, moved * point.Location, style, stroke),
            Primitive.Geometry { Value: Brep brep } => Pushed(pipeline, moved, () => pipeline.DrawBrepWires(brep, stroke)),
            Primitive.Geometry { Value: Mesh mesh } => Pushed(pipeline, moved, () => pipeline.DrawMeshWires(mesh, stroke)),
            Primitive.Geometry { Value: SubD subd } => Pushed(pipeline, moved, () => pipeline.DrawSubDWires(subd, stroke, width)),
            Primitive.Geometry { Value: Extrusion extrusion } => Pushed(pipeline, moved, () => pipeline.DrawExtrusionWires(extrusion, stroke, width)),
            Primitive.Geometry { Value: Surface surface } => Pushed(pipeline, moved, () => pipeline.DrawSurface(surface, stroke, width)),
            Primitive.Geometry { Value: PointCloud cloud } => Pushed(pipeline, moved, () => pipeline.DrawPointCloud(cloud, (float)style.Extent.Map(extent => extent.Value(Scope)).IfNone(width), stroke)),
            Primitive.Geometry { Value: Hatch hatch } => Pushed(pipeline, moved, () => pipeline.DrawHatch(hatch, Colored(style.Fill).IfNone(stroke), stroke)),
            Primitive.Geometry { Value: TextDot dot } => Pushed(pipeline, moved, () => pipeline.DrawDot(dot, Colored(style.Fill).IfNone(stroke), Colored(style.Ink).IfNone(Color.White), stroke)),
            Primitive.Geometry { Value: AnnotationBase annotation } => Pushed(pipeline, moved, () => pipeline.DrawAnnotation(annotation, stroke)),
            Primitive.Geometry { Value: Light light } => Pushed(pipeline, moved, () => pipeline.DrawLight(light, stroke)),
            Primitive.Geometry { Value: InstanceReferenceGeometry placed } => Optional(_document.InstanceDefinitions.FindId(placed.ParentIdefId))
                .Map(definition => toSeq(definition.GetObjects()).Iter(found => Pushed(pipeline, moved * placed.Xform, () => pipeline.DrawObject(found))))
                .IfNone(unit),
            Primitive.Geometry => unit,
            Primitive.Grip grip => Pinned(pipeline, moved * grip.At.Value(Scope), grip, style, stroke),
            Primitive.Path { Through: [var at] } => Dotted(pipeline, moved * at.Value(Scope), style, stroke),
            Primitive.Path path => Pushed(pipeline, moved, () => Pathed(pipeline, path, path.Through.Map(place => place.Value(Scope)).Strict(), stroke, width)),
            Primitive.Sector sector => Pushed(pipeline, moved, () => pipeline.DrawArc(new Arc(new Circle(sector.Plane, sector.Outer.Value(Scope)), new Interval(sector.From.Value(Scope), sector.To.Value(Scope))), stroke, width)),
            Primitive.Samples { Values: var values, Across: var across, Along: var along } => Pushed(pipeline, moved, () => pipeline.DrawPolyline(values.Map((value, index) => new Point3d(
                across.From.Value(Scope) + (across.To.Value(Scope) - across.From.Value(Scope)) * index / double.Max(1d, values.Count - 1d),
                along.From.Value(Scope) + (along.To.Value(Scope) - along.From.Value(Scope)) * value, 0d)), stroke, width)),
            Primitive.Ruler ruler => Ruled(pipeline, moved, ruler, style, stroke, width),
            Primitive.Shape { Form: var form, Unit: var unit, Sweep: var sweep } => Pushed(pipeline, moved * unit, () => Shaped(pipeline, form, sweep, stroke, width)),
            Primitive.Label { Places: [var place, ..] } label => Lettered(pipeline, Written(label.Readout), moved * label.At.Value(Scope), place.Offset, place.Horizontal, place.Vertical, style, stroke),
            Primitive.Label => unit,
            Primitive.Image image => Imaged(pipeline, moved * image.At.Value(Scope), image),
            Primitive.Object { Id: var id } => Optional(_document.Objects.FindId(id)).Map(found => Pushed(pipeline, moved, () => pipeline.DrawObject(found))).IfNone(unit),
            Primitive.Built or CameraPicture => unit,
        };

    private static Unit Pushed(DisplayPipeline pipeline, Transform moved, Action draw) {
        pipeline.PushModelTransform(moved);
        draw();
        pipeline.PopModelTransform();
        return unit;
    }

    private Unit Dotted(DisplayPipeline pipeline, Point3d at, WidgetStyle style, Color stroke)
        => fun(() => pipeline.DrawPoint(at, style.Point.IfNone(PointStyle.RoundControlPoint), (float)style.Extent.Map(held => held.Value(Scope)).IfNone(3d), stroke))();

    private Unit Pinned(DisplayPipeline pipeline, Point3d at, Primitive.Grip grip, WidgetStyle style, Color stroke)
        => fun(() => pipeline.DrawPoint(
            at,
            grip.Point.IfNone(style.Point.IfNone(PointStyle.RoundControlPoint)),
            stroke,
            Colored(style.Fill).IfNone(Color.White),
            grip.Radius.IfNone((float)style.Extent.Map(held => held.Value(Scope)).IfNone(3d)),
            grip.Stroke.IfNone(1f),
            0f,
            (float)grip.Rotation,
            diameterIsInPixels: true,
            autoScaleForDpi: true))()
            .Return(grip.Direction.Map(mark => fun(() => pipeline.DrawArrow(new Line(at, mark.Along * mark.Length.IfNone(1f)), stroke))()).IfNone(unit))
            .Return(grip.Dot.Map(text => fun(() => pipeline.DrawDot(at, text, stroke, Colored(style.Ink).IfNone(Color.White)))()).IfNone(unit));

    private static Unit Pathed(DisplayPipeline pipeline, Primitive.Path path, Seq<Point3d> through, Color stroke, int width) {
        Seq<Point3d> closed = Closed(through, path.Closed);
        using Curve? curve = path switch {
            { Degree: > 1, Interpolated: true } => Curve.CreateInterpolatedCurve(closed, path.Degree),
            { Degree: > 1 } => Curve.CreateControlPointCurve(closed, path.Degree),
            _ => new PolylineCurve(closed),
        };
        return Optional(curve).Map(held => fun(() => pipeline.DrawCurve(held, stroke, width))()).IfNone(unit)
            .Return(Arrowed(pipeline, path.Start, through.Tail.Head, through.Head, stroke))
            .Return(Arrowed(pipeline, path.End, through.Init.Last, through.Last, stroke));
    }

    private static Seq<Point3d> Closed(Seq<Point3d> through, bool closed) => closed ? through + through.Head.ToSeq() : through;

    private static Unit Arrowed(DisplayPipeline pipeline, DimensionStyle.ArrowType arrow, Option<Point3d> tail, Option<Point3d> tip, Color stroke)
        => arrow switch {
            DimensionStyle.ArrowType.None => unit,
            _ => tail.Bind(start => tip.Map(end => fun(() => pipeline.DrawArrow(new Line(start, end), stroke))())).IfNone(unit),
        };

    private static Unit Shaped(DisplayPipeline pipeline, WidgetShape form, Option<Sweep> sweep, Color stroke, int width)
        => (form switch {
            WidgetShape.Box => fun(() => pipeline.DrawBox(s_unit, stroke, width))(),
            WidgetShape.Plane { Forward: var forward, Backward: var backward } => fun(() => pipeline.DrawPolyline(
                    Seq(new Point3d(-1d, -1d, 0d), new Point3d(1d, -1d, 0d), new Point3d(1d, 1d, 0d), new Point3d(-1d, 1d, 0d), new Point3d(-1d, -1d, 0d)), stroke, width))()
                .Return(forward ? fun(() => pipeline.DrawArrow(new Line(Point3d.Origin, Vector3d.ZAxis), stroke))() : unit)
                .Return(backward ? fun(() => pipeline.DrawArrow(new Line(Point3d.Origin, -Vector3d.ZAxis), stroke))() : unit),
            WidgetShape.Ellipsoid => fun(() => pipeline.DrawSphere(new Sphere(Point3d.Origin, 1d), stroke, width))(),
            WidgetShape.Cylinder => fun(() => pipeline.DrawCylinder(new Cylinder(new Circle(new Plane(new Point3d(0d, 0d, -1d), Vector3d.ZAxis), 1d), 2d), stroke, width))(),
        })
            .Return(sweep.Map(held => Swept(pipeline, held, stroke, width)).IfNone(unit));

    private static Unit Swept(DisplayPipeline pipeline, Sweep sweep, Color stroke, int width)
        => toSeq(Range(0, sweep.Latitudes)).Iter(index => pipeline.DrawPolyline(
                Shares(Samples).Map(share => Spherical(sweep.Horizontal.ParameterAt(share), sweep.Vertical.ParameterAt(Shares(sweep.Latitudes)[index]))),
                stroke, sweep.LatitudeHighlight.Exists(held => held == index) ? 2 * width : width))
            .Return(toSeq(Range(0, sweep.Longitudes)).Iter(index => pipeline.DrawPolyline(
                Shares(Samples).Map(share => Spherical(sweep.Horizontal.ParameterAt(Shares(sweep.Longitudes)[index]), sweep.Vertical.ParameterAt(share))),
                stroke, sweep.LongitudeHighlight.Exists(held => held == index) ? 2 * width : width)));

    private static Seq<double> Shares(int count) => toSeq(Range(0, count)).Map(index => count > 1 ? index / (count - 1d) : 0.5d).Strict();

    private static Point3d Spherical(double longitude, double latitude)
        => new(double.Cos(latitude) * double.Cos(longitude), double.Cos(latitude) * double.Sin(longitude), double.Sin(latitude));

    // --- [RULERS]

    private Unit Ruled(DisplayPipeline pipeline, Transform moved, Primitive.Ruler ruler, WidgetStyle style, Color stroke, int width)
        => ruler.Drawn.Map(drawn => (From: drawn.From.Value(Scope), To: drawn.To.Value(Scope))).IfNone(() => (From: ruler.Rail.From.Value(Scope), To: ruler.Rail.To.Value(Scope))) switch {
            var (start, end) when double.IsFinite(start) && double.IsFinite(end) => Shares(Samples)
                .Map(share => ruler.Rail.At(Scope, start + (end - start) * share).Map(frame => moved * frame.Origin))
                .Traverse(static at => at).As()
                .Map(rail => fun(() => pipeline.DrawPolyline(rail, stroke, width))().Return(Ticked(pipeline, moved, ruler, style, stroke, (start, end), rail)))
                .IfFail(unit),
            _ => unit,
        };

    private Unit Ticked(DisplayPipeline pipeline, Transform moved, Primitive.Ruler ruler, WidgetStyle style, Color stroke, (double From, double To) span, Seq<Point3d> rail)
        => (pipeline.Viewport.GetWorldToScreenScale(rail[rail.Count / 2], out double pixels), pixels, double.Abs(span.To - span.From)) switch {
            (true, > 0d, > 0d and var values) => (rail.Zip(rail.Tail, static (first, second) => first.DistanceTo(second)).Sum(static step => step) / values * pixels) switch {
                var perValue => Graduated(ruler, perValue, ruler.TickSpacing)
                    .Map(ticks => Marked(pipeline, moved, ruler, ticks, Graduated(ruler, perValue, ruler.Spacing), span, 1d / pixels, style, stroke))
                    .IfNone(unit),
            },
            _ => unit,
        };

    private static Option<Graduation> Graduated(Primitive.Ruler ruler, double pixelsPerValue, double spacing)
        => ruler.Graduations.Find(held => held.Step * pixelsPerValue >= spacing);

    private bool Carries(Graduation graduation, double value)
        => graduation.Marks.IsEmpty
            ? double.Abs(Math.IEEERemainder(value, graduation.Step)) <= graduation.Step * 1e-9
            : graduation.Marks.Exists(mark => double.Abs(mark.Value(Scope) - value) <= double.Max(double.Abs(value), 1d) * 1e-9);

    private Unit Marked(
        DisplayPipeline pipeline, Transform moved, Primitive.Ruler ruler, Graduation graduation, Option<Graduation> labels, (double From, double To) span, double perPixel, WidgetStyle style, Color stroke)
        => (graduation.Marks.IsEmpty ? Stepped(graduation.Step, span) : graduation.Marks.Map(mark => mark.Value(Scope)))
            .Map(value => (Value: value, Major: labels.Exists(label => Carries(label, value))))
            .Iter(mark => ignore(ruler.Rail.At(Scope, mark.Value).Map(frame => (At: moved * frame.Origin, Across: Across(pipeline, moved, frame))).Map(tick =>
                Sided(ruler.Side).Iter(side => fun(() => pipeline.DrawLine(tick.At, tick.At + tick.Across * side * (mark.Major ? ruler.Major : ruler.Minor) * perPixel, stroke))())
                    .Return(mark.Major && ruler.Labeled
                        ? Lettered(pipeline, Written(new Readout(new ReadoutRun.Value(mark.Value, labels.Map(static label => label.Format).IfNone(graduation.Format)))), tick.At + tick.Across * Sided(ruler.Side).Head.IfNone(1d) * (ruler.Major + style.Gap.IfNone(4d)) * perPixel,
                            Vector2d.Zero, TextHorizontalAlignment.Center, TextVerticalAlignment.Middle, style, stroke)
                        : unit)).IfFail(unit)));

    private static Seq<double> Stepped(double step, (double From, double To) span)
        => step > 0d && double.IsFinite(step)
            ? toSeq(Range((int)double.Ceiling(double.Min(span.From, span.To) / step), (int)double.Floor(double.Max(span.From, span.To) / step) - (int)double.Ceiling(double.Min(span.From, span.To) / step) + 1)).Map(index => index * step).Strict()
            : [];

    private static Seq<double> Sided(RulerSide side)
        => Seq((rasm_rhino_ruler_flags.left, 1d), (rasm_rhino_ruler_flags.right, -1d)).Filter(row => side.Flags.HasFlag(row.Item1)).Map(static row => row.Item2);

    private static Vector3d Across(DisplayPipeline pipeline, Transform moved, Plane frame)
        => Vector3d.CrossProduct(pipeline.Viewport.CameraDirection, moved * frame.XAxis) switch {
            { Length: > 0d } across => across / across.Length,
            _ => Vector3d.Zero,
        };

    // --- [TEXT]

    private Unit Lettered(DisplayPipeline pipeline, string text, Point3d at, Vector2d offset, TextHorizontalAlignment horizontal, TextVerticalAlignment vertical, WidgetStyle style, Color stroke)
        => fun(() => pipeline.Draw2dText(
            style.Uppercase.IfNone(noneValue: false) ? text.ToUpper(Culture) : text,
            Colored(style.Ink).IfNone(stroke),
            pipeline.Viewport.WorldToClient(at) + offset,
            horizontal,
            vertical,
            (float)style.FontSize.Map(held => held.Value(Scope)).IfNone(12d),
            style.Face.IfNone(AppearanceSettings.DefaultFontFaceName),
            bold: style.Weight.Exists(static weight => weight >= Rhino.DocObjects.Font.FontWeight.Bold),
            italic: style.Slant.Exists(static slant => slant is not Rhino.DocObjects.Font.FontStyle.Upright),
            underline: false,
            strikethrough: false,
            applyKerning: style.Tracking.IsNone))();

    private string Written(Readout readout)
        => string.Concat(readout.Runs.Filter(run => run.When.Value(Scope) > 0d).Choose(run => run switch {
            ReadoutRun.Text { Content: var content } => Some(content),
            ReadoutRun.Value { Of: var value, Format: ReadoutFormat.Measured { Dimension: var dimension } } => Some(Format.Write(dimension, value.Value(Scope))),
            ReadoutRun.Value { Of: var value, Format: ReadoutFormat.Named { Labels: var labels } } => labels.At((int)double.Round(value.Value(Scope), MidpointRounding.ToEven)),
            ReadoutRun.Value { Of: var value, Format: ReadoutFormat.Split { Pieces: var pieces } } => Some(Pieced(value.Value(Scope), pieces)),
            ReadoutRun.Displacement => None,
        }));

    private string Pieced(double value, Seq<SplitPiece> pieces)
        => Joined(pieces.Fold((Text: "", Remainder: double.Floor(value)), (held, piece) => (
            Text: string.Concat(piece.Separator, ((long)(held.Remainder % piece.Radix)).ToString(Culture).PadLeft(piece.Padding, '0'), held.Text),
            Remainder: double.Floor(held.Remainder / piece.Radix))));

    private string Joined((string Text, double Remainder) held) => string.Concat(((long)held.Remainder).ToString(Culture), held.Text);

    // --- [IMAGES]

    private Unit Imaged(DisplayPipeline pipeline, Point3d at, Primitive.Image image)
        => (image.Of, pipeline.Viewport.WorldToClient(at), (int)image.Width.Value(Scope), (int)image.Height.Value(Scope)) switch {
            (DisplayImage.Path { Outline: var outline, Stroke: var pen }, var corner, _, _) => outline.Figures.Iter(figure => pipeline.DrawPolyline(
                (Seq(figure.Start) + figure.Segments.Bind(static segment => segment.Points)).Map(point => pipeline.Viewport.ClientToWorld(corner + new Vector2d(point.X, point.Y)).From),
                pen.Map(static held => held.Color).IfNone(Color.Black))),
            (DisplayImage.Svg or DisplayImage.Pixels, var corner, > 0 and var wide, > 0 and var high) => Bitmap(image.Of).Map(bitmap => fun(() => pipeline.DrawBitmap(bitmap, (int)corner.X, (int)corner.Y, wide, high))()).IfNone(unit),
            (DisplayImage.Svg or DisplayImage.Pixels, _, _, _) => unit,
        };

    private Option<DisplayBitmap> Bitmap(DisplayImage image)
        => _bitmaps.Swap(held => held.ContainsKey(image) ? held : held.Add(image, new Lazy<Option<DisplayBitmap>>(() => Pictured(image)))).Find(image).Bind(static held => held.Value);

    private static Option<DisplayBitmap> Pictured(DisplayImage image)
        => image switch {
            DisplayImage.Svg { Text: var text, Size: var size } => Optional(DrawingUtilities.BitmapFromSvg(text, size.Width, size.Height)).Map(static picture => {
                using (picture)
                    return new DisplayBitmap(picture);
            }),
            DisplayImage.Pixels pixels when pixels.Format == DisplayPixelFormat.Bgra8 || pixels.Format == DisplayPixelFormat.Rgba8 => Copied(pixels),
            DisplayImage.Pixels or DisplayImage.Path => None,
        };

    private static DisplayBitmap Copied(DisplayImage.Pixels pixels) {
        int stride = pixels.Size.Width * pixels.Format.Bytes;
        uint[] words = [.. MemoryMarshal.Cast<byte, uint>(pixels.Data.Span).ToArray().Select(word => pixels.Format == DisplayPixelFormat.Rgba8 ? (word & 0xFF00FF00u) | ((word & 0xFFu) << 16) | ((word >> 16) & 0xFFu) : word)];
        byte[] bytes = MemoryMarshal.AsBytes(words.AsSpan()).ToArray();
        using Bitmap bitmap = new(pixels.Size.Width, pixels.Size.Height, PixelFormat.Format32bppArgb);
        BitmapData rows = bitmap.LockBits(new Rectangle(System.Drawing.Point.Empty, pixels.Size), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
        toSeq(Range(0, pixels.Size.Height)).Iter(row => Marshal.Copy(bytes, (pixels.BottomUp ? pixels.Size.Height - 1 - row : row) * stride, rows.Scan0 + (nint)row * rows.Stride, stride));
        bitmap.UnlockBits(rows);
        return new DisplayBitmap(bitmap);
    }

    // --- [OBJECTS]

    private sealed class PartControl(OverlayHost<TState> host)
        : UserInterfaceControl(System.Drawing.Point.Empty, new Size((int)Eto.Forms.Screen.DisplayBounds.Width, (int)Eto.Forms.Screen.DisplayBounds.Height)) {
        protected override void OnDraw(DrawEventArgs args)
            => ignore(host._source.Residence is Residence.Overlay { Viewports: { IsSome: true } views } && !views.Exists(shows => shows(args.Viewport.ParentView)) ? unit : host.Paint(args.Display));

        protected override bool IsMouseOver(MouseState mouse) => host.Over(mouse);

        protected override void OnMouseEnter(MouseState mouse)
            => Tooltip = Conversions.Unset(host._hovered.Value.Bind(static part => part.Tooltip | part.Input.Held.Bind(static bound => bound.Text)));

        protected override void OnMouseLeave(MouseState mouse) => host.Left();

        protected override void OnMouseDown(MouseState mouse) => RunCommand(mouse);

        protected override Result OnRunCommand(RhinoDoc doc, RunMode mode, MouseState mouse)
            => host._hovered.Value.Match(
                Some: part => Session.Run(Commits.Commit(doc, part.Tooltip.IfNone(typeof(TState).Name), host.Run(doc, part)).Map(static _ => unit)).Match(Succ: static _ => Result.Success, Fail: static _ => Result.Failure),
                None: static () => Result.Nothing);
    }

    private sealed class AxisGrip(OverlayHost<TState> host, WidgetPart part, Vector3d axis) : DirectionGripUserInterfaceObject(part.Anchor(host.Scope), axis) {
        protected override void OnDrag(Point3d newLocation, MouseState mouse) => ignore(Session.Run(host.Moved(part, newLocation, EditPhase.Preview)));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(host.Moved(part, GripLocation, EditPhase.Commit)));
    }

    private sealed class TurnGrip(OverlayHost<TState> host, WidgetPart part, Motion.Rotate rotate) : RotationGripUserInterfaceObject(rotate.Plane, part.Anchor(host.Scope).DistanceTo(rotate.Plane.Origin)) {
        protected override void OnRotationDrag(double angle, MouseState mouse)
            => ignore(Session.Run(host.Moved(part, Transform.Rotation(angle, rotate.Plane.ZAxis, rotate.Plane.Origin) * part.Anchor(host.Scope), EditPhase.Preview)));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(host.Moved(part, GripLocation, EditPhase.Commit)));
    }

    private sealed class PathGrip : GripUserInterfaceObject {
        private readonly OverlayHost<TState> _host;
        private readonly WidgetPart _part;

        public PathGrip(OverlayHost<TState> host, WidgetPart part, Motion.Along along) : base(part.Anchor(host.Scope)) {
            (_host, _part) = (host, part);
            along.Rail.Shaped(host.Scope).Iter(Constrain);
        }

        protected override void OnDrag(Point3d newLocation, MouseState mouse) => ignore(Session.Run(_host.Moved(_part, newLocation, EditPhase.Preview)));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(_host.Moved(_part, GripLocation, EditPhase.Commit)));
    }

    private sealed class FreeGrip : GripUserInterfaceObject {
        private readonly OverlayHost<TState> _host;
        private readonly WidgetPart _part;

        public FreeGrip(OverlayHost<TState> host, WidgetPart part, Drag drag) : base(part.Anchor(host.Scope)) {
            (_host, _part) = (host, part);
            ObjectSnapPermitted = drag.Guide.Permits.HasFlag(GuidePermits.ObjectSnap);
            SetSnapPoints(drag.SnapPoints);
        }

        protected override void OnDrag(Point3d newLocation, MouseState mouse) => ignore(Session.Run(_host.Moved(_part, newLocation, EditPhase.Preview)));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(_host.Moved(_part, GripLocation, EditPhase.Commit)));
    }
}
