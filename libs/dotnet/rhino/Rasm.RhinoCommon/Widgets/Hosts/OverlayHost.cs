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
using Rasm.UI.Media;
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

    private QuantityFormat Format => RhinoQuantities.Of(_document, coordinates: true);

    private ScalarScope Scope => _current.Value.Scope;

    private ScalarScope Resting()
        => ScalarScope.Resting((part, state) => (state == WidgetStyleState.Hover && Matches(_hovered.Value, part))
                || (state == WidgetStyleState.Pressed && Matches(_pressed.Value, part))
                || (state == WidgetStyleState.Disabled && !(part.Enabled && part.Group.ForAll(static group => group.Enabled))),
            KeyModifiers.None,
            1d);

    private static bool Matches(Option<WidgetPart> held, WidgetPart part) {
        WidgetPart group = part.Group.IfNone(part);
        return held.Map(active => active.Group.IfNone(active)).Exists(active =>
            ReferenceEquals(active.Identity, group.Identity) || (active.Frame == group.Frame && group.Keyed.Exists(key => active.Keyed == Some(key))));
    }

    // --- [HOSTING]

    internal static IO<(ShownWidget Shown, IO<Unit> Refreshed)> Open(WidgetSource<TState>.State source,
        RhinoDoc document, IO<(Widget Widget, WidgetState<TState> State)> defined, WidgetNeeds needs)
        => from first in defined
           from palette in Paletted
           let host = new OverlayHost<TState>(source, document, defined, first.Widget, palette)
           from removed in Scopes.Released(host.Removed.Bind(_ => host.Disposed))
           from added in host.Added
           from drawn in source.Host is WidgetHost.Drawn
               ? unitIO
               : new ViewConduit(new ConduitChannel.Drawn(FrameStage.Overlay, args =>
                   ignore(host.Shows(args.Viewport) ? host.Paint(args.Display) : unit))).Enable(new Redraw.Overlays())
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
            : (from grips in IO.lift(() => Shown.Parts.Filter(part => part.Viewport.IsNone && Live(part))
                   .Choose(part => Gripped(part).Map(grip => (Grip: grip, Part: part))).Strict())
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
            from placed in _source.Host switch {
                WidgetHost.Drawn => unitIO,
                _ => (_pressed.Value.IsSome ? IO.lift(() => _grips.Value.Iter(row => row.Grip.GripLocation = row.Part.Anchor(Scope)))
                    : Removed.Bind(_ => Added)) >> IO.lift(_document.Views.Redraw),
            }
            select unit).OnMainThread;

    // --- [GRIPS]

    private Option<GripUserInterfaceObject> Gripped(WidgetPart part)
        => (part.Input switch {
            PartInput.Hold { Drag.Motions: [Motion.Translate { Axes: var axes, Plane: var plane }] } when axes == Axes.X || axes == Axes.Y || axes == Axes.Z
                => Some<GripUserInterfaceObject>(new AxisGrip(this, part, axes.Along(plane).Head.IfNone(plane.ZAxis))),
            PartInput.Hold { Drag.Motions: [Motion.Rotate rotate] } => from circle in rotate.Turning(Scope, part.Anchor(Scope))
                                                                       from view in Optional(_document.Views.ActiveView)
                                                                       select (GripUserInterfaceObject)new TurnGrip(this, part, circle.Plane,
                                                                           view.ActiveViewport.WorldToClient(circle.Center)
                                                                               .DistanceTo(view.ActiveViewport.WorldToClient(circle.PointAt(0d)))
                                                                           / view.DisplayPipeline.DpiScale),
            PartInput.Hold { Drag: { Motions: [Motion.Along or Motion.Translate] } drag } => Some<GripUserInterfaceObject>(new PointGrip(this, part, drag)),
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

    private bool Live(WidgetPart part) => part.Input is not PartInput.Passive && part.Enabled && part.Shown.ForAll(shown => shown.Value(Scope) > 0d);

    private Option<WidgetPart> Hit(RhinoViewport viewport, System.Drawing.Point at)
        => toSeq(Shown.Parts.Filter(part => part.Viewport.ForAll(viewport.Id.Equals) && Live(part))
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
            .Map(moved => new BoundingBox(part.Primitives.Bind(primitive => primitive.Positions(Scope)).Map(place => moved * place))).IfFail(BoundingBox.Empty)));

    private bool Shows(RhinoViewport viewport)
        => Optional(viewport.ParentView).Exists(view => _source.Host is WidgetHost.Overlay overlay
            ? overlay.Document.ForAll(held => view.Document?.RuntimeSerialNumber == held.RuntimeSerialNumber)
                && overlay.Viewports.ForAll(shows => shows(view))
                && (overlay.View is not ViewScope.Active || view.Document?.Views.ActiveView?.ActiveViewportID == viewport.Id)
            : view.Document?.RuntimeSerialNumber == _document.RuntimeSerialNumber);

    private Unit Paint(DisplayPipeline pipeline)
        => FrameStage.Completes(pipeline) && !Shown.Output ? unit
            : Painted(pipeline, WidgetStyleSheet.Base.Combine(Shown.StyleSheet), Scope with {
                PointSize = pipeline.DisplayPipelineAttributes.PointRadius,
                Viewport = at => new Point2d((float)at.X * pipeline.Viewport.Size.Width / pipeline.DpiScale, (float)at.Y * pipeline.Viewport.Size.Height / pipeline.DpiScale),
                Projected = (part, axis) => Origin(part).Map(place => pipeline.Viewport.WorldToClient(place)[axis] / pipeline.DpiScale).IfFail(double.NaN),
                Proximity = part => Distance(pipeline, part, Point3d.Origin),
                ProximityAt = (part, at) => Distance(pipeline, part, at),
                PointAt = part => Origin(part).Map(place => (pipeline.Viewport.GetWorldToScreenScale(place, out double pixels), pixels) switch {
                    (true, > 0d) => pipeline.DpiScale / pixels,
                    _ => 0d,
                }).IfFail(0d),
                Seen = part => Origin(part).Map(place => Sighted(pipeline, place) ? 1d : 0d).IfFail(1d),
                Taken = (first, second) => Fits(pipeline, first) || !Fits(pipeline, second) ? 0d : 1d,
            });

    private double Distance(DisplayPipeline pipeline, WidgetPart part, Point3d at)
        => (from moved in part.Placed(Scope).ToOption()
            from pointer in _source.Pointer.Value.Filter(point => point.Viewport == pipeline.Viewport.Id)
            select pipeline.Viewport.WorldToClient(moved * at).DistanceTo(pointer.Client) / pipeline.DpiScale).IfNone(double.MaxValue);

    private Fin<Point3d> Origin(WidgetPart part) => part.Placed(Scope).Map(static moved => moved * Point3d.Origin);

    private bool Fits(DisplayPipeline pipeline, WidgetPart part) => Origin(part).Map(pipeline.IsVisible).IfFail(static _ => false);

    private static unsafe bool Sighted(DisplayPipeline pipeline, Point3d place)
        => Native.Available
            ? Native.Value<bool>(place, seen => HostNative.rhino_depth_seen((void*)Rhino.Runtime.Interop.NativeNonConstPointer(pipeline), place, seen), pipeline)
                .IfFail(_ => pipeline.IsVisible(place))
            : pipeline.IsVisible(place);

    private Unit Painted(DisplayPipeline pipeline, WidgetStyleSheet sheet, ScalarScope scope)
        => Shown.Parts.Filter(part => part.Viewport.ForAll(pipeline.Viewport.Id.Equals)).Map(part => (Part: part, Style: sheet[part.Role, part.Series].Combine(part.Style)))
            .Filter(row => row.Part.Shown.ForAll(shown => shown.Value(scope) > 0d) && Revealed(row.Part, row.Style, scope))
            .Iter(row => row.Part.Placed(scope).Iter(moved => {
                WidgetStyle style = Stated(row.Part, row.Style, scope);
                Color stroke = Colored(style.Stroke, scope).IfNone(Color.Black);
                int width = (int)double.Max(1d, style.Width.Map(held => held.Value(scope)).IfNone(1d) * style.WidthFactor.IfNone(1d) * pipeline.DpiScale);
                row.Part.Primitives.Iter(primitive => Drawn(pipeline, moved, primitive, style, stroke, width, scope));
            }));

    private bool Revealed(WidgetPart part, WidgetStyle style, ScalarScope scope)
        => style.Reveal.ForAll(reveal => reveal.Lowered switch {
            rhino_reveal.always => true,
            rhino_reveal.engaged => Matches(_hovered.Value, part) || Matches(_pressed.Value, part),
            rhino_reveal.held => Matches(_pressed.Value, part),
            rhino_reveal.near => Matches(_hovered.Value, part) || Matches(_pressed.Value, part) || scope.Proximity(part) < reveal.Approach.T1,
        });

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
            Primitive.Geometry { Value: Rhino.Geometry.Point point } => Dotted(pipeline, moved * point.Location, style, stroke, scope),
            Primitive.Grip grip => Pinned(pipeline, moved * grip.At.Value(scope), grip, style, stroke, scope),
            Primitive.Path { Through: [var at] } => Dotted(pipeline, moved * at.Value(scope), style, stroke, scope),
            Primitive.Ruler ruler => Ruled(pipeline, moved, ruler, style, stroke, width, scope),
            Primitive.Label { Places: [var place, ..] } label => Lettered(pipeline, label.Readout.Written(Format, scope),
                moved * label.At.Value(scope), place.Offset, place.Horizontal, place.Vertical, style, stroke, scope),
            Primitive.Label => unit,
            Primitive.Image image => Imaged(pipeline, pipeline.ModelTransform * moved * image.At.Value(scope), image, scope),
            Primitive.Built or Primitive.Painting or Primitive.Burst or Primitive.Field or Primitive.Inset or CameraPicture => unit,
            Primitive.Geometry { Value: Curve curve } => Modeled(pipeline, moved, display => fun(() => display.DrawCurve(curve, stroke, width))()),
            Primitive.Geometry { Value: Brep brep } => Modeled(pipeline, moved, display => fun(() => display.DrawBrepWires(brep, stroke))()),
            Primitive.Geometry { Value: Mesh mesh } => Modeled(pipeline, moved, display => fun(() => display.DrawMeshWires(mesh, stroke))()),
            Primitive.Geometry { Value: SubD subd } => Modeled(pipeline, moved, display => fun(() => display.DrawSubDWires(subd, stroke, width))()),
            Primitive.Geometry { Value: Extrusion extrusion } => Modeled(pipeline, moved, display => fun(() => display.DrawExtrusionWires(extrusion, stroke, width))()),
            Primitive.Geometry { Value: Surface surface } => Modeled(pipeline, moved, display => fun(() => display.DrawSurface(surface, stroke, width))()),
            Primitive.Geometry { Value: PointCloud cloud } => Modeled(pipeline, moved,
                display => fun(() => display.DrawPointCloud(cloud, (float)style.Extent.Map(extent => extent.Value(scope)).IfNone(width), stroke))()),
            Primitive.Geometry { Value: Hatch hatch } => Modeled(pipeline, moved, display => fun(() => display.DrawHatch(hatch, Colored(style.Fill, scope).IfNone(stroke), stroke))()),
            Primitive.Geometry { Value: TextDot dot } => Modeled(pipeline, moved, display => fun(() => display.DrawDot(dot,
                Colored(style.Fill, scope).IfNone(stroke), Colored(style.Ink, scope).IfNone(Color.White), stroke))()),
            Primitive.Geometry { Value: AnnotationBase annotation } => Modeled(pipeline, moved, display => fun(() => display.DrawAnnotation(annotation, stroke))()),
            Primitive.Geometry { Value: Light light } => Modeled(pipeline, moved, display => fun(() => display.DrawLight(light, stroke))()),
            Primitive.Geometry { Value: InstanceReferenceGeometry placed } => Modeled(pipeline, moved * placed.Xform,
                display => Optional(_document.InstanceDefinitions.FindId(placed.ParentIdefId)).Iter(display.DrawInstanceDefinition)),
            Primitive.Geometry => unit,
            Primitive.Object { Id: var id } => Modeled(pipeline, moved, display => Optional(_document.Objects.FindId(id)).Iter(display.DrawObject)),
            Primitive.Shape shape => Modeled(pipeline, moved * shape.Unit, display => Shaped(display, shape.Form, shape.Sweep, stroke, width)),
            Primitive.Path { ScreenRectangle: true } plate => Plated(pipeline, moved, plate, style, scope),
            Primitive.Path path => Modeled(pipeline, moved, display => Pathed(display, path, path.Through.Map(place => place.Value(scope)).Strict(), stroke, width)),
            Primitive.Sector sector => Modeled(pipeline, moved, display => fun(() => display.DrawArc(sector.Swept(scope), stroke, width))()),
            Primitive.Samples { Values: var values, Across: var across, Along: var along } => Modeled(pipeline, moved,
                display => fun(() => display.DrawPolyline(values.Map((value, index) => new Point3d(
                    across.From.Value(scope) + (across.To.Value(scope) - across.From.Value(scope)) * index / double.Max(1d, values.Count - 1d),
                    along.From.Value(scope) + (along.To.Value(scope) - along.From.Value(scope)) * value, 0d)), stroke, width))()),
        };

    private static Unit Modeled(DisplayPipeline pipeline, Transform model, Func<DisplayPipeline, Fin<Unit>> draw) => DrawState.Within([new DrawState.Model(model)], draw)(pipeline).ThrowIfFail();

    private Unit Plated(DisplayPipeline pipeline, Transform moved, Primitive.Path plate, WidgetStyle style, ScalarScope scope) {
        Transform placed = pipeline.ModelTransform * moved;
        Seq<Point2d> through = plate.Through.Map(point => pipeline.Viewport.WorldToClient(placed * point.Value(scope))).Strict();
        Point2d low = new(through.Min(static point => point.X), through.Min(static point => point.Y));
        Point2d high = new(through.Max(static point => point.X), through.Max(static point => point.Y));
        Corners corners = style.Corners.IfNone(default(Corners));
        float dpi = pipeline.DpiScale;
        float width = (float)(style.Width.Map(value => value.Value(scope)).IfNone(0d) * style.WidthFactor.IfNone(1d) * dpi);
        return fun(() => pipeline.DrawRoundedRectangle(new PointF((float)(low.X + high.X) / 2f, (float)(low.Y + high.Y) / 2f), (float)(high.X - low.X), (float)(high.Y - low.Y),
            corners.TopLeft * dpi, corners.TopRight * dpi, corners.BottomRight * dpi, corners.BottomLeft * dpi, Colored(style.Stroke, scope).IfNone(Color.Transparent), width,
            Colored(style.Fill, scope).IfNone(Color.Transparent)))();
    }

    private static Unit Dotted(DisplayPipeline pipeline, Point3d at, WidgetStyle style, Color stroke, ScalarScope scope)
        => fun(() => pipeline.DrawPoint(at, style.Point.IfNone(PointStyle.RoundControlPoint),
            (float)style.Extent.Map(held => held.Value(scope)).IfNone(3d), stroke))();

    private Unit Pinned(DisplayPipeline pipeline, Point3d at, Primitive.Grip grip, WidgetStyle style, Color stroke, ScalarScope scope)
        => fun(() => pipeline.DrawPoint(
            at,
            grip.Point.IfNone(style.Point.IfNone(PointStyle.RoundControlPoint)),
            stroke,
            Colored(style.Fill, scope).IfNone(Color.White),
            grip.Radius.Map(static radius => 2f * radius).IfNone((float)style.Extent.Map(held => held.Value(scope)).IfNone(3d)),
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

    private static Point3d Spherical(double longitude, double latitude) => new(double.Cos(latitude) * double.Cos(longitude), double.Cos(latitude) * double.Sin(longitude), double.Sin(latitude));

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
        bool scaled = pipeline.Viewport.GetWorldToScreenScale(rail[rail.Count / 2], out double pixels) && pixels > 0d;
        double perValue = double.Abs(span.To - span.From) switch {
            > 0d and var values => rail.Zip(rail.Tail, static (first, second) => first.DistanceTo(second)).Sum(static step => step) / values * pixels,
            _ => double.PositiveInfinity,
        };
        return scaled
            ? Graduated(ruler, perValue, ruler.TickSpacing * pipeline.DpiScale)
                .Map(ticks => Marked(pipeline, moved, ruler, ticks, Graduated(ruler, perValue, ruler.Spacing * pipeline.DpiScale), span, pipeline.DpiScale / pixels,
                    style, stroke, scope))
                .IfNone(unit)
            : unit;
    }

    private static Option<Graduation> Graduated(Primitive.Ruler ruler, double pixelsPerValue, double spacing) => ruler.Graduations.Find(held => held.Step * pixelsPerValue >= spacing);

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
                        ? Lettered(pipeline, new Readout(new ReadoutRun.Value(mark.Value, labels.Map(static label => label.Format).IfNone(graduation.Format))).Written(
                            Format, scope), tick.At + tick.Across * Sided(ruler.Side).Head.IfNone(1d) * (ruler.Major + style.Gap.IfNone(4d)) * perPoint,
                            Vector2d.Zero, TextHorizontalAlignment.Center, TextVerticalAlignment.Middle, style, stroke, scope)
                        : unit)).IfFail(unit)));

    private static Seq<double> Stepped(double step, (double From, double To) span)
        => step > 0d && double.IsFinite(step)
            ? toSeq(Range((int)double.Ceiling(double.Min(span.From, span.To) / step), (int)double.Floor(double.Max(span.From, span.To) / step)
                - (int)double.Ceiling(double.Min(span.From, span.To) / step) + 1)).Map(index => index * step).Strict()
            : [];

    private static Seq<double> Sided(RulerSide side) => Seq((rhino_ruler_flags.left, 1d), (rhino_ruler_flags.right, -1d)).Filter(row => side.Flags.HasFlag(row.Item1)).Map(static row => row.Item2);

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
            pipeline.Viewport.WorldToClient(pipeline.ModelTransform * at) + offset * pipeline.DpiScale,
            horizontal,
            vertical,
            (float)(style.FontSize.Map(held => held.Value(scope)).IfNone(12d) * pipeline.DpiScale),
            style.Face.IfNone(AppearanceSettings.DefaultFontFaceName),
            bold: style.Weight.Exists(static weight => weight >= Rhino.DocObjects.Font.FontWeight.Bold),
            italic: style.Slant.Exists(static slant => slant is Rhino.DocObjects.Font.FontStyle.Italic or Rhino.DocObjects.Font.FontStyle.Oblique),
            underline: false,
            strikethrough: false,
            applyKerning: true))();

    // --- [IMAGES]

    private Unit Imaged(DisplayPipeline pipeline, Point3d at, Primitive.Image image, ScalarScope scope)
        => (image.Of, pipeline.Viewport.WorldToClient(at), (int)(image.Width.Value(scope) * pipeline.DpiScale), (int)(image.Height.Value(scope) * pipeline.DpiScale)) switch {
            (DisplayImage.Path { Outline: var outline, Stroke: var pen }, var corner, _, _) => outline.Figures.Iter(figure => pipeline.Draw2dPolyline(
                [.. (Seq(figure.Start) + figure.Segments.Bind(static segment => segment.Points))
                    .Map(point => new Point2f(corner.X + point.X * pipeline.DpiScale, corner.Y + point.Y * pipeline.DpiScale))],
                pen.IfNone(static () => new DisplayPen()), figure.Closed)),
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
            => host.Shown.Parts.Filter(part => part.Viewport.ForAll(id => mouse.View?.ActiveViewportID == id) && host.Live(part))
                .Find(part => mouse.IsMouseOver(part.Anchor(host.Scope)))
                .Map(part => ignore(host._hovered.Swap(_ => Some(part))).Return(ignore(host._source.Hovered.Swap(_ => part.HoverKey))).Return(anything: true))
                .IfNone(noneValue: false);

        protected override void OnMouseEnter(MouseState mouse) => Tooltip = Conversions.Unset(host._hovered.Value.Bind(static part => part.Tooltip | part.Input.Held.Bind(static bound => bound.Text)));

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
        protected override void OnDrag(Point3d newLocation, MouseState mouse)
            => ignore(Session.Run(IO.lift(fun(() => base.OnDrag(newLocation, mouse))).Bind(_ => host.Moved(part, GripLocation, EditPhase.Preview))));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(host.Moved(part, GripLocation, EditPhase.Commit)));
    }

    private sealed class TurnGrip(OverlayHost<TState> host, WidgetPart part, Plane pivot, double pixels) : RotationGripUserInterfaceObject(pivot, pixels) {
        private readonly Atom<Point3d> _turned = Atom(part.Anchor(host.Scope));
        private readonly (Vector3d Axis, Point3d Origin) _pivot = (pivot.ZAxis, pivot.Origin);

        protected override void OnRotationDrag(double angle, MouseState mouse)
            => ignore(Session.Run(IO.lift(fun(() => base.OnRotationDrag(angle, mouse)))
                .Bind(_ => _turned.SwapIO(at => Transform.Rotation(angle, _pivot.Axis, _pivot.Origin) * at))
                .Bind(at => host.Moved(part, at, EditPhase.Preview))));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(host.Moved(part, _turned.Value, EditPhase.Commit)));
    }

    private sealed class PointGrip : GripUserInterfaceObject {
        private readonly OverlayHost<TState> _host;
        private readonly WidgetPart _part;

        public PointGrip(OverlayHost<TState> host, WidgetPart part, Drag drag) : base(part.Anchor(host.Scope)) {
            (_host, _part) = (host, part);
            ObjectSnapPermitted = drag.Guide.Permits.HasFlag(GuidePermits.ObjectSnap);
            SetSnapPoints(drag.SnapPoints);
            drag.Motions.Choose(static motion => Optional(motion as Motion.Along)).Head.Bind(along => along.Rail.Shaped(host.Scope).ToOption()).Iter(Constrain);
        }

        protected override void OnDrag(Point3d newLocation, MouseState mouse)
            => ignore(Session.Run(IO.lift(fun(() => base.OnDrag(newLocation, mouse))).Bind(_ => _host.Moved(_part, GripLocation, EditPhase.Preview))));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(_host.Moved(_part, GripLocation, EditPhase.Commit)));
    }
}
