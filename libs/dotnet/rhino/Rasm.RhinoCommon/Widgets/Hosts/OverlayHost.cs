using System.Drawing;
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
    private readonly Atom<(Widget Widget, Func<ThemeKey, Fin<Unicolour>> Palette, ScalarScope Scope)> _current;
    private readonly Atom<Option<WidgetPart>> _hovered = Atom(Option<WidgetPart>.None);
    private readonly Atom<Option<WidgetPart>> _pressed = Atom(Option<WidgetPart>.None);
    private readonly Atom<Seq<UserInterfaceObjectBase>> _objects = Atom(Seq<UserInterfaceObjectBase>());
    private readonly Atom<Seq<(GripUserInterfaceObject Grip, WidgetPart Part)>> _grips = Atom(Seq<(GripUserInterfaceObject Grip, WidgetPart Part)>());
    private readonly Atom<HashMap<DisplayImage, Lazy<Option<DisplayBitmap>>>> _bitmaps = Atom(HashMap<DisplayImage, Lazy<Option<DisplayBitmap>>>());

    private OverlayHost(WidgetSource<TState>.State source, RhinoDoc document,
        IO<(Widget Widget, WidgetState<TState> State)> defined, Widget first, Func<ThemeKey, Fin<Unicolour>> palette)
        => (_source, _document, _defined, _current) = (source, document, defined, Atom((first, palette, Resting())));

    private Widget Shown => _current.Value.Widget;

    private QuantityFormat Format => RhinoQuantities.Of(_document).Rescaled(LengthUnit.Scale(in LengthUnit.Meters, _document.ModelUnits));

    private ScalarScope Scope => _current.Value.Scope;

    private ScalarScope Resting()
        => ScalarScope.Resting((part, state) => (state == WidgetStyleState.Hover && _hovered.Value.Exists(held => ReferenceEquals(held.Identity, part.Identity)))
                || (state == WidgetStyleState.Pressed && _pressed.Value.Exists(held => ReferenceEquals(held.Identity, part.Identity)))
                || (state == WidgetStyleState.Disabled && !part.Enabled),
            KeyModifiers.None,
            ModelAidSettings.MousePickboxRadius);

    // --- [HOSTING]

    internal static IO<(ShownWidget Shown, IO<Unit> Refreshed)> Open(WidgetSource<TState>.State source,
        RhinoDoc document, IO<(Widget Widget, WidgetState<TState> State)> defined, WidgetNeeds needs)
        => from first in defined
           from palette in Paletted
           let host = new OverlayHost<TState>(source, document, defined, first.Widget, palette)
           from added in host.Added
           from drawn in source.Host is WidgetHost.Drawn
               ? unitIO
               : new Display.Conduits.Conduit(new ConduitChannel.Drawn(FrameStage.Overlay, args =>
                   ignore(host.Shows(args.Viewport) ? host.Paint(args.Display) : unit))).Enable(new Redraw.Overlays())
           from removed in Scopes.Released(host.Removed.Bind(_ => host.Disposed))
           select (new ShownWidget(IO.lift(() => host.Bounds), needs) {
               Targets = IO.lift(() => host.Shown.Targets(host.Scope)),
               Painted = pipeline => IO.lift(() => host.Paint(pipeline)),
               Pressed = (doc, viewport, at) => host.Hit(viewport, at).Match(Some: part => host.Run(doc, part), None: static () => unitIO),
           }, host.Refreshed);

    private static IO<Func<ThemeKey, Fin<Unicolour>>> Paletted
        => RhinoTheme.HostPalette.Map(static palette => (Func<ThemeKey, Fin<Unicolour>>)(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key))));

    private IO<Unit> Added
        => _source.Host is WidgetHost.Drawn
            ? unitIO
            : (from grips in IO.lift(() => Shown.Parts.Choose(part => Gripped(part).Map(grip => (Grip: grip, Part: part))).Strict())
               let objects = Seq<UserInterfaceObjectBase>(new PartControl(this) {
                   BoundToActiveView = _source.Host is WidgetHost.Overlay { View: ViewScope.Active },
                   DisplayOrder = 1,
               }) + grips.Map(static row => (UserInterfaceObjectBase)row.Grip)
               from gripped in _grips.SwapIO(_ => grips)
               from held in _objects.SwapIO(_ => objects)
               from registered in objects.Traverse(item => Calls.Accepted(() => _source.Host is WidgetHost.Overlay { Document.IsNone: true }
                   ? item.RegisterForAllDocuments()
                   : _document.ViewUserInterface.Add(item, _group))).As()
               select unit).OnMainThread;

    private IO<Unit> Removed
        => IO.lift(() => _source.Host is WidgetHost.Overlay { Document.IsNone: true }
            ? _objects.Value.Iter(static item => item.Unregister())
            : ignore(_document.ViewUserInterface.RemoveByGroupId(_group))).OnMainThread;

    private IO<Unit> Disposed
        => IO.lift(() => toSeq(_bitmaps.Swap(static _ => []).Values).Filter(static held => held.IsValueCreated)
            .Map(static held => held.Value).Somes().Iter(static bitmap => bitmap.Dispose()));

    internal IO<Unit> Refreshed
        => (from held in _defined
            from palette in Paletted
            let next = (held.Widget, palette, Resting())
            from installed in _current.SwapIO(_ => next)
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

    private Option<WidgetPart> Hit(RhinoViewport viewport, System.Drawing.Point at)
        => toSeq(Shown.Parts.Filter(static part => part.Input is not PartInput.Passive && part.Enabled)
                .Map(part => (Part: part, Distance: viewport.WorldToClient(part.Anchor(Scope)).DistanceTo(new Point2d(at.X, at.Y))))
                .Filter(static row => row.Distance <= ModelAidSettings.MousePickboxRadius)
                .OrderBy(static row => row.Distance))
            .Head
            .Map(static row => row.Part);

    private IO<Unit> Run(RhinoDoc doc, WidgetPart part)
        => (from pressed in _pressed.SwapIO(_ => Some(part))
            let prompt = (part.Tooltip | part.Input.Held.Map(static bound => bound.Name)).IfNone(typeof(TState).Name)
            from ran in part.Input switch {
                PartInput.Press { Run: var edit } => edit.Ran([], part.Anchor(Scope)),
                PartInput.Choose { Of: var bound, Value: var value } => IO.lift(BoundComponents.For(bound)
                    .Bind(codec => codec.Written(bound, [value], EditPhase.Commit))).Bind(static write => write),
                PartInput.Hold => part.Held(doc, Scope, PickMoment.Release, _source.Together, _source.Theme.Value)
                    .Map(held => Prompt.Of(prompt, held.Request, held.Commit).Ask(doc)).IfNone(unitIO),
                PartInput.Enclose { Members: var members } => Prompt.Of(prompt, new WindowRequest(WindowShape.Rectangle), IO<Unit> (WindowPick pick) =>
                    pick.At.Match(
                        Left: static IO<Unit> (System.Drawing.Point _) => unitIO,
                        Right: IO<Unit> (Rectangle area) => pick.View.Map(view => Viewports.With(doc, view.Viewport, IO<Unit> (ViewportRef held) => members
                            .Map(member => (Member: member, Client: held.Viewport.WorldToClient(member.At.Value(Scope))))
                            .Filter(row => area.Contains(System.Drawing.Point.Round(new PointF((float)row.Client.X, (float)row.Client.Y))))
                            .Traverse(row => row.Member.Flag.Write(EditPhase.Commit, value: true)).As().Map(static _ => unit))).IfNone(unitIO))).Ask(doc),
                PartInput.Carry { Drop: var drop, Onto: var onto } => Prompt.Of(prompt, new ObjectRequest(onto) { End = new SelectionEnd.OnEnter() }, picked =>
                    picked.Head.Map(target => drop.Ran(picked, target.SelectionPoint())).IfNone(unitIO)).Ask(doc),
                PartInput.Passive => unitIO,
            }
            select ran).Ensuring(_pressed.SwapIO(static _ => None).Map(static _ => unit));

    // --- [DRAWING]

    private BoundingBox Bounds
        => Shown.Parts.Fold(BoundingBox.Empty, (box, part) => BoundingBox.Union(box, part.Placed(Scope)
            .Map(moved => new BoundingBox(part.Primitives.Bind(primitive => primitive.Positions).Map(place => moved * place.Value(Scope)))).IfFail(BoundingBox.Empty)));

    private bool Shows(RhinoViewport viewport)
        => Optional(viewport.ParentView).Exists(view => _source.Host is WidgetHost.Overlay overlay
            ? overlay.Document.ForAll(held => view.Document?.RuntimeSerialNumber == held.RuntimeSerialNumber)
                && overlay.Viewports.ForAll(shows => shows(view))
                && (overlay.View is not ViewScope.Active || view.Document?.Views.ActiveView?.ActiveViewportID == viewport.Id)
            : view.Document?.RuntimeSerialNumber == _document.RuntimeSerialNumber);

    private Unit Paint(DisplayPipeline pipeline)
        => FrameStage.Completes(pipeline) && !Shown.Output ? unit
            : Painted(pipeline, WidgetStyleSheet.Base.Combine(Shown.StyleSheet), Scope with {
                Proximity = part => Origin(part).Map(place => {
                    Eto.Drawing.PointF pointer = Eto.Forms.Mouse.Position;
                    System.Drawing.Rectangle rectangle = pipeline.Viewport.ParentView.ScreenRectangle;
                    Point2d at = pipeline.Viewport.WorldToClient(place);
                    return at.DistanceTo(new Point2d(pointer.X - rectangle.X, pointer.Y - rectangle.Y)) / pipeline.DpiScale;
                }).IfFail(double.MaxValue),
                PointAt = part => Origin(part).Map(place => (pipeline.Viewport.GetWorldToScreenScale(place, out double pixels), pixels) switch {
                    (true, > 0d) => pipeline.DpiScale / pixels,
                    _ => 0d,
                }).IfFail(0d),
                Seen = part => Origin(part).Map(place => Sighted(pipeline, place) ? 1d : 0d).IfFail(1d),
            });

    private Fin<Point3d> Origin(WidgetPart part) => part.Placed(Scope).Map(static moved => moved * Point3d.Origin);

    private static unsafe bool Sighted(DisplayPipeline pipeline, Point3d place)
        => Native.Available
            ? Native.Value<bool>(place, seen => HostNative.rhino_depth_seen((void*)Rhino.Runtime.Interop.NativeNonConstPointer(pipeline), place, seen), pipeline)
                .IfFail(_ => pipeline.IsVisible(place))
            : pipeline.IsVisible(place);

    private Unit Painted(DisplayPipeline pipeline, WidgetStyleSheet sheet, ScalarScope scope)
        => Shown.Parts.Map(part => (Part: part, Style: sheet[part.Role, part.Series].Combine(part.Style)))
            .Filter(row => row.Part.Shown.ForAll(shown => shown.Value(scope) > 0d) && Revealed(row.Part, row.Style))
            .Iter(row => row.Part.Placed(scope).Iter(moved => {
                WidgetStyle style = Stated(row.Part, row.Style, scope);
                Color stroke = Colored(style.Stroke, scope).IfNone(Color.Black);
                int width = (int)double.Max(1d, style.Width.Map(held => held.Value(scope)).IfNone(1d) * style.WidthFactor.IfNone(1d) * pipeline.DpiScale);
                row.Part.Primitives.Iter(primitive => Drawn(pipeline, moved, primitive, style, stroke, width, scope));
            }));

    private bool Revealed(WidgetPart part, WidgetStyle style)
        => style.Reveal.Filter(static reveal => reveal != WidgetReveal.Always)
            .ForAll(reveal => (reveal == WidgetReveal.Held ? _pressed.Value : _hovered.Value | _pressed.Value)
                .Exists(held => ReferenceEquals(held.Group.IfNone(held).Identity, part.Group.IfNone(part).Identity)));

    private static WidgetStyle Stated(WidgetPart part, WidgetStyle style, ScalarScope scope)
        => toSeq(WidgetStyleState.Items).Filter(state => scope.In(part, state))
            .Fold(style with { States = [] }, (held, state) => held.Combine(style.States.Find(state).IfNone(WidgetStyle.Empty)));

    private Option<Color> Colored(Option<WidgetPaint> paint, ScalarScope scope)
        => paint.Bind(held => held switch {
            WidgetPaint.Fixed { Color: var binding } => _current.Value.Palette(RhinoTheme.ViewportBackground)
                .Bind(ground => RhinoTheme.Resolved(binding, _current.Value.Palette, ground, 0d)).ToOption().Map(RhinoTheme.ToColor),
            WidgetPaint.Hsv hsv => Some(RhinoTheme.ToColor(new Unicolour(ColourSpace.Hsb, double.RadiansToDegrees(hsv.Hue.Value(scope)),
                hsv.Saturation.Value(scope), hsv.Value.Value(scope), hsv.Alpha.Value(scope)))),
            WidgetPaint.Ramp { At: var at, Stops: var stops } => (stops.Find(stop => stop.Position.Value(scope) >= at.Value(scope)) || stops.Last)
                .Bind(stop => stop.Color.Match(Left: binding => Colored(Some<WidgetPaint>(binding), scope), Right: hsv => Colored(Some<WidgetPaint>(hsv), scope))),
            WidgetPaint.Shifted => None,
        });

    private Unit Drawn(DisplayPipeline pipeline, Transform moved, Primitive primitive, WidgetStyle style, Color stroke, int width, ScalarScope scope)
        => primitive switch {
            Primitive.Geometry { Value: Curve curve } => Pushed(pipeline, moved, () => pipeline.DrawCurve(curve, stroke, width)),
            Primitive.Geometry { Value: Rhino.Geometry.Point point } => Dotted(pipeline, moved * point.Location, style, stroke, scope),
            Primitive.Geometry { Value: Brep brep } => Pushed(pipeline, moved, () => pipeline.DrawBrepWires(brep, stroke)),
            Primitive.Geometry { Value: Mesh mesh } => Pushed(pipeline, moved, () => pipeline.DrawMeshWires(mesh, stroke)),
            Primitive.Geometry { Value: SubD subd } => Pushed(pipeline, moved, () => pipeline.DrawSubDWires(subd, stroke, width)),
            Primitive.Geometry { Value: Extrusion extrusion } => Pushed(pipeline, moved, () => pipeline.DrawExtrusionWires(extrusion, stroke, width)),
            Primitive.Geometry { Value: Surface surface } => Pushed(pipeline, moved, () => pipeline.DrawSurface(surface, stroke, width)),
            Primitive.Geometry { Value: PointCloud cloud } => Pushed(pipeline, moved,
                () => pipeline.DrawPointCloud(cloud, (float)style.Extent.Map(extent => extent.Value(scope)).IfNone(width), stroke)),
            Primitive.Geometry { Value: Hatch hatch } => Pushed(pipeline, moved, () => pipeline.DrawHatch(hatch, Colored(style.Fill, scope).IfNone(stroke), stroke)),
            Primitive.Geometry { Value: TextDot dot } => Pushed(pipeline, moved, () => pipeline.DrawDot(dot,
                Colored(style.Fill, scope).IfNone(stroke), Colored(style.Ink, scope).IfNone(Color.White), stroke)),
            Primitive.Geometry { Value: AnnotationBase annotation } => Pushed(pipeline, moved, () => pipeline.DrawAnnotation(annotation, stroke)),
            Primitive.Geometry { Value: Light light } => Pushed(pipeline, moved, () => pipeline.DrawLight(light, stroke)),
            Primitive.Geometry { Value: InstanceReferenceGeometry placed } => Optional(_document.InstanceDefinitions.FindId(placed.ParentIdefId))
                .Map(definition => toSeq(definition.GetObjects()).Iter(found => Pushed(pipeline, moved * placed.Xform, () => pipeline.DrawObject(found))))
                .IfNone(unit),
            Primitive.Geometry => unit,
            Primitive.Grip grip => Pinned(pipeline, moved * grip.At.Value(scope), grip, style, stroke, scope),
            Primitive.Path { Through: [var at] } => Dotted(pipeline, moved * at.Value(scope), style, stroke, scope),
            Primitive.Path path => Pushed(pipeline, moved, () => Pathed(pipeline, path, path.Through.Map(place => place.Value(scope)).Strict(), stroke, width)),
            Primitive.Sector sector => Pushed(pipeline, moved, () => pipeline.DrawArc(new Arc(new Circle(sector.Plane,
                sector.Outer.Value(scope)), new Interval(sector.From.Value(scope), sector.To.Value(scope))), stroke, width)),
            Primitive.Samples { Values: var values, Across: var across, Along: var along } =>
                Pushed(pipeline, moved, () => pipeline.DrawPolyline(values.Map((value, index) => new Point3d(
                across.From.Value(scope) + (across.To.Value(scope) - across.From.Value(scope)) * index / double.Max(1d, values.Count - 1d),
                along.From.Value(scope) + (along.To.Value(scope) - along.From.Value(scope)) * value, 0d)), stroke, width)),
            Primitive.Ruler ruler => Ruled(pipeline, moved, ruler, style, stroke, width, scope),
            Primitive.Shape { Form: var form, Unit: var unit, Sweep: var sweep } => Pushed(pipeline, moved * unit, () => Shaped(pipeline, form, sweep, stroke, width)),
            Primitive.Label { Places: [var place, ..] } label => Lettered(pipeline, Written(label.Readout, scope),
                moved * label.At.Value(scope), place.Offset, place.Horizontal, place.Vertical, style, stroke, scope),
            Primitive.Label => unit,
            Primitive.Image image => Imaged(pipeline, moved * image.At.Value(scope), image, scope),
            Primitive.Object { Id: var id } => Optional(_document.Objects.FindId(id)).Map(found => Pushed(pipeline, moved, () => pipeline.DrawObject(found))).IfNone(unit),
            Primitive.Built or Primitive.Painting or Primitive.Burst or Primitive.Field or Primitive.Inset or CameraPicture => unit,
        };

    private static Unit Pushed(DisplayPipeline pipeline, Transform moved, Action draw) {
        pipeline.PushModelTransform(moved);
        try {
            draw();
            return unit;
        } finally {
            pipeline.PopModelTransform();
        }
    }

    private static Unit Dotted(DisplayPipeline pipeline, Point3d at, WidgetStyle style, Color stroke, ScalarScope scope)
        => fun(() => pipeline.DrawPoint(at, style.Point.IfNone(PointStyle.RoundControlPoint),
            (float)(style.Extent.Map(held => held.Value(scope)).IfNone(3d) * pipeline.DpiScale), stroke))();

    private Unit Pinned(DisplayPipeline pipeline, Point3d at, Primitive.Grip grip, WidgetStyle style, Color stroke, ScalarScope scope)
        => fun(() => pipeline.DrawPoint(
            at,
            grip.Point.IfNone(style.Point.IfNone(PointStyle.RoundControlPoint)),
            stroke,
            Colored(style.Fill, scope).IfNone(Color.White),
            grip.Radius.IfNone((float)style.Extent.Map(held => held.Value(scope)).IfNone(3d)),
            grip.Stroke.IfNone(1f),
            0f,
            (float)grip.Rotation,
            diameterIsInPixels: true,
            autoScaleForDpi: true))()
            .Return(grip.Direction.Map(mark => fun(() => pipeline.DrawArrow(new Line(at, mark.Along * mark.Length.IfNone(1f)), stroke))()).IfNone(unit))
            .Return(grip.Dot.Map(text => fun(() => pipeline.DrawDot(at, text, stroke, Colored(style.Ink, scope).IfNone(Color.White)))()).IfNone(unit));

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

    private Unit Ruled(DisplayPipeline pipeline, Transform moved, Primitive.Ruler ruler, WidgetStyle style, Color stroke, int width, ScalarScope scope)
        => ruler.Drawn.Map(drawn => (From: drawn.From.Value(scope), To: drawn.To.Value(scope)))
            .IfNone(() => (From: ruler.Rail.From.Value(scope), To: ruler.Rail.To.Value(scope))) switch {
                var (start, end) when double.IsFinite(start) && double.IsFinite(end) => Shares(Samples)
                    .Map(share => ruler.Rail.At(scope, start + (end - start) * share).Map(frame => moved * frame.Origin))
                    .Traverse(static at => at).As()
                    .Map(rail => fun(() => pipeline.DrawPolyline(rail, stroke, width))().Return(Ticked(pipeline, moved, ruler, style, stroke, (start, end), rail, scope)))
                    .IfFail(unit),
                _ => unit,
            };

    private Unit Ticked(DisplayPipeline pipeline, Transform moved, Primitive.Ruler ruler,
        WidgetStyle style, Color stroke, (double From, double To) span, Seq<Point3d> rail, ScalarScope scope) {
        Unit Draw(double pixels, double values) {
            double perValue = rail.Zip(rail.Tail, static (first, second) => first.DistanceTo(second)).Sum(static step => step) / values * pixels;
            return Graduated(ruler, perValue, ruler.TickSpacing * pipeline.DpiScale)
                .Map(ticks => Marked(pipeline, moved, ruler, ticks, Graduated(ruler, perValue,
                    ruler.Spacing * pipeline.DpiScale), span, pipeline.DpiScale / pixels, style, stroke, scope))
                .IfNone(unit);
        }

        return (pipeline.Viewport.GetWorldToScreenScale(rail[rail.Count / 2], out double pixels), pixels, double.Abs(span.To - span.From)) switch {
            (true, > 0d, > 0d and var values) => Draw(pixels, values),
            _ => unit,
        };
    }

    private static Option<Graduation> Graduated(Primitive.Ruler ruler, double pixelsPerValue, double spacing)
        => ruler.Graduations.Find(held => held.Step * pixelsPerValue >= spacing);

    private static bool Carries(Graduation graduation, double value, ScalarScope scope)
        => graduation.Marks.IsEmpty
            ? double.Abs(Math.IEEERemainder(value, graduation.Step)) <= graduation.Step * 1e-9
            : graduation.Marks.Exists(mark => double.Abs(mark.Value(scope) - value) <= double.Max(double.Abs(value), 1d) * 1e-9);

    private Unit Marked(
        DisplayPipeline pipeline, Transform moved, Primitive.Ruler ruler, Graduation graduation, Option<Graduation> labels,
            (double From, double To) span, double perPoint, WidgetStyle style, Color stroke, ScalarScope scope)
        => (graduation.Marks.IsEmpty ? Stepped(graduation.Step, span) : graduation.Marks.Map(mark => mark.Value(scope)))
            .Map(value => (Value: value, Major: labels.Exists(label => Carries(label, value, scope))))
            .Iter(mark => ignore(ruler.Rail.At(scope, mark.Value).Map(frame => (At: moved * frame.Origin, Across: Across(pipeline, moved, frame))).Map(tick =>
                Sided(ruler.Side).Iter(side => fun(() => pipeline.DrawLine(tick.At, tick.At + tick.Across * side * (mark.Major ? ruler.Major : ruler.Minor) * perPoint, stroke))())
                    .Return(mark.Major && ruler.Labeled
                        ? Lettered(pipeline, Written(new Readout(new ReadoutRun.Value(mark.Value, labels.Map(static label => label.Format).IfNone(graduation.Format))),
                            scope), tick.At + tick.Across * Sided(ruler.Side).Head.IfNone(1d) * (ruler.Major + style.Gap.IfNone(4d)) * perPoint,
                            Vector2d.Zero, TextHorizontalAlignment.Center, TextVerticalAlignment.Middle, style, stroke, scope)
                        : unit)).IfFail(unit)));

    private static Seq<double> Stepped(double step, (double From, double To) span)
        => step > 0d && double.IsFinite(step)
            ? toSeq(Range((int)double.Ceiling(double.Min(span.From, span.To) / step), (int)double.Floor(double.Max(span.From, span.To) / step)
                - (int)double.Ceiling(double.Min(span.From, span.To) / step) + 1)).Map(index => index * step).Strict()
            : [];

    private static Seq<double> Sided(RulerSide side)
        => Seq((rhino_ruler_flags.left, 1d), (rhino_ruler_flags.right, -1d)).Filter(row => side.Flags.HasFlag(row.Item1)).Map(static row => row.Item2);

    private static Vector3d Across(DisplayPipeline pipeline, Transform moved, Plane frame)
        => Vector3d.CrossProduct(pipeline.Viewport.CameraDirection, moved * frame.XAxis) switch {
            { Length: > 0d } across => across / across.Length,
            _ => Vector3d.Zero,
        };

    // --- [TEXT]

    private Unit Lettered(DisplayPipeline pipeline, string text, Point3d at, Vector2d offset,
        TextHorizontalAlignment horizontal, TextVerticalAlignment vertical, WidgetStyle style, Color stroke, ScalarScope scope)
        => fun(() => pipeline.Draw2dText(
            style.Uppercase.IfNone(noneValue: false) ? text.ToUpper(Format.Culture) : text,
            Colored(style.Ink, scope).IfNone(stroke),
            pipeline.Viewport.WorldToClient(at) + offset * pipeline.DpiScale,
            horizontal,
            vertical,
            (float)(style.FontSize.Map(held => held.Value(scope)).IfNone(12d) * pipeline.DpiScale),
            style.Face.IfNone(AppearanceSettings.DefaultFontFaceName),
            bold: style.Weight.Exists(static weight => weight >= Rhino.DocObjects.Font.FontWeight.Bold),
            italic: style.Slant.Exists(static slant => slant is not Rhino.DocObjects.Font.FontStyle.Upright),
            underline: false,
            strikethrough: false,
            applyKerning: style.Tracking.IsNone))();

    private string Written(Readout readout, ScalarScope scope)
        => string.Concat(readout.Runs.Filter(run => run.When.Value(scope) > 0d).Choose(run => run switch {
            ReadoutRun.Text { Content: var content } => Some(content),
            ReadoutRun.Value { Of: var value, Format: ReadoutFormat.Measured { Notation: var notation } } => Some(Format.Write(notation, value.Value(scope))),
            ReadoutRun.Value { Of: var value, Format: ReadoutFormat.Named { Labels: var labels } } => labels.At((int)double.Round(value.Value(scope), MidpointRounding.ToEven)),
            ReadoutRun.Value { Of: var value, Format: ReadoutFormat.Split { Pieces: var pieces } } => Some(Pieced(value.Value(scope), pieces)),
            ReadoutRun.Field field => Some(Written(new Readout(new ReadoutRun.Value(field.Of.Number(), field.Format)), scope)),
            ReadoutRun.Displacement => None,
        }));

    private string Pieced(double value, Seq<SplitPiece> pieces)
        => Joined(pieces.Fold((Text: "", Remainder: double.Floor(value)), (held, piece) => (
            Text: string.Concat(piece.Separator, ((long)(held.Remainder % piece.Radix)).ToString(Format.Culture).PadLeft(piece.Padding, '0'), held.Text),
            Remainder: double.Floor(held.Remainder / piece.Radix))));

    private string Joined((string Text, double Remainder) held) => string.Concat(((long)held.Remainder).ToString(Format.Culture), held.Text);

    // --- [IMAGES]

    private Unit Imaged(DisplayPipeline pipeline, Point3d at, Primitive.Image image, ScalarScope scope)
        => (image.Of, pipeline.Viewport.WorldToClient(at), (int)(image.Width.Value(scope) * pipeline.DpiScale), (int)(image.Height.Value(scope) * pipeline.DpiScale)) switch {
            (DisplayImage.Path { Outline: var outline, Stroke: var pen }, var corner, _, _) => outline.Figures.Iter(figure => pipeline.DrawPolyline(
                (Seq(figure.Start) + figure.Segments.Bind(static segment => segment.Points))
                    .Map(point => pipeline.Viewport.ClientToWorld(corner + new Vector2d(point.X, point.Y) * pipeline.DpiScale).From),
                pen.Map(static held => held.Color).IfNone(Color.Black))),
            (DisplayImage.Svg or DisplayImage.Pixels, var corner, > 0 and var wide, > 0 and var high) => Bitmap(image.Of)
                .Map(bitmap => fun(() => pipeline.DrawBitmap(bitmap, (int)corner.X, (int)corner.Y, wide, high))()).IfNone(unit),
            (DisplayImage.Svg or DisplayImage.Pixels, _, _, _) => unit,
        };

    private Option<DisplayBitmap> Bitmap(DisplayImage image)
        => _bitmaps.Swap(held => held.ContainsKey(image) ? held : held.Add(image, new Lazy<Option<DisplayBitmap>>(() => Pictured(image))))
            .Find(image).Bind(static held => held.Value);

    private static Option<DisplayBitmap> Pictured(DisplayImage image)
        => image switch {
            DisplayImage.Svg { Text: var text, Size: var size } => Optional(DrawingUtilities.BitmapFromSvg(text, size.Width, size.Height)).Map(static picture => {
                using (picture)
                    return new DisplayBitmap(picture);
            }),
            DisplayImage.Pixels pixels => pixels.Bitmap().Match(
                Succ: static bitmap => Some(bitmap),
                Fail: static error => Session.Failed(error, nameof(Pictured)).Return(Option<DisplayBitmap>.None)),
            DisplayImage.Path => None,
        };

    // --- [OBJECTS]

    private sealed class PartControl(OverlayHost<TState> host)
        : UserInterfaceControl(System.Drawing.Point.Empty, new Size((int)Eto.Forms.Screen.DisplayBounds.Width, (int)Eto.Forms.Screen.DisplayBounds.Height)) {
        protected override bool IsMouseOver(MouseState mouse)
            => host.Shown.Parts.Filter(static part => part.Input is not PartInput.Passive && part.Enabled)
                .Find(part => mouse.IsMouseOver(part.Anchor(host.Scope)))
                .Map(part => ignore(host._hovered.Swap(_ => Some(part))).Return(ignore(host._source.Hovered.Swap(_ => part.Keyed))).Return(anything: true))
                .IfNone(noneValue: false);

        protected override void OnMouseEnter(MouseState mouse)
            => Tooltip = Conversions.Unset(host._hovered.Value.Bind(static part => part.Tooltip | part.Input.Held.Bind(static bound => bound.Text)));

        protected override void OnMouseLeave(MouseState mouse) {
            host._hovered.Swap(static _ => None);
            host._source.Hovered.Swap(static _ => None);
        }

        protected override void OnMouseDown(MouseState mouse) => RunCommand(mouse);

        protected override Result OnRunCommand(RhinoDoc doc, RunMode mode, MouseState mouse)
            => host._hovered.Value.Match(
                Some: part => Session.Run(host.Run(doc, part)).Match(Succ: static _ => Result.Success, Fail: static _ => Result.Failure),
                None: static () => Result.Nothing);
    }

    private sealed class AxisGrip(OverlayHost<TState> host, WidgetPart part, Vector3d axis) : DirectionGripUserInterfaceObject(part.Anchor(host.Scope), axis) {
        protected override void OnDrag(Point3d newLocation, MouseState mouse) => ignore(Session.Run(host.Moved(part, newLocation, EditPhase.Preview)));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(host.Moved(part, GripLocation, EditPhase.Commit)));
    }

    private sealed class TurnGrip(OverlayHost<TState> host, WidgetPart part, Motion.Rotate rotate)
        : RotationGripUserInterfaceObject(rotate.Plane, part.Anchor(host.Scope).DistanceTo(rotate.Plane.Origin)) {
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
