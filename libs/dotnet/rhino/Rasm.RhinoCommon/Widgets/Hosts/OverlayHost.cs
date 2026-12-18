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
    private readonly Atom<(Widget Widget, WidgetPresence Presence, Func<ThemeKey, Fin<Unicolour>> Palette, WidgetStyleSheet Styles, QuantityFormat Format)> _current;
    private readonly Atom<Option<WidgetPart>> _hovered = Atom(Option<WidgetPart>.None);
    private readonly Atom<Option<WidgetPart>> _pressed = Atom(Option<WidgetPart>.None);
    private readonly Atom<Seq<(GripUserInterfaceObject Grip, WidgetPart Part)>> _grips = Atom(Seq<(GripUserInterfaceObject Grip, WidgetPart Part)>());
    private readonly Atom<HashMap<DisplayImage, Lazy<Option<DisplayBitmap>>>> _bitmaps = Atom(HashMap<DisplayImage, Lazy<Option<DisplayBitmap>>>());

    private OverlayHost(WidgetSource<TState>.State source, RhinoDoc document,
        IO<(Widget Widget, WidgetState<TState> State)> defined, Widget first, WidgetPresence presence, Func<ThemeKey, Fin<Unicolour>> palette) {
        (_source, _document, _defined, _current) = (source, document, defined, Atom(Held(document, first, presence, palette)));
        Scope = ScalarScope.Resting((part, state) => state.Lowered switch {
            rhino_style_state.hover => Matches(_hovered.Value, part),
            rhino_style_state.pressed => Matches(_pressed.Value, part),
            rhino_style_state.disabled => !(Presence.Enabled && part.Enabled && part.Group.ForAll(static group => group.Enabled)),
            rhino_style_state.idle or rhino_style_state.selected or rhino_style_state.focused or rhino_style_state.faulted => false,
        }, KeyModifiers.None, 1d);
    }

    private static (Widget Widget, WidgetPresence Presence, Func<ThemeKey, Fin<Unicolour>> Palette, WidgetStyleSheet Styles, QuantityFormat Format) Held(
        RhinoDoc document, Widget widget, WidgetPresence presence, Func<ThemeKey, Fin<Unicolour>> palette)
        => (widget, presence, palette, WidgetStyleSheet.Base.Combine(widget.StyleSheet).Combine(presence.StyleSheet), RhinoQuantities.Of(document, coordinates: true));

    private Widget Shown => _current.Value.Widget;

    private WidgetPresence Presence => _current.Value.Presence;

    private WidgetStyleSheet Styles => _current.Value.Styles;

    private double Scale => double.Max(Presence.Scale, 0.25d);

    private QuantityFormat Format => _current.Value.Format;

    private ScalarScope Scope { get; }

    private static bool Matches(Option<WidgetPart> held, WidgetPart part) {
        WidgetPart group = part.Group.IfNone(part);
        return held.Map(active => active.Group.IfNone(active)).Exists(active =>
            ReferenceEquals(active.Identity, group.Identity) || (active.Frame == group.Frame && group.Keyed.Exists(key => active.Keyed == Some(key))));
    }

    // --- [HOSTING]

    internal static IO<(ShownWidget Shown, IO<Unit> Refreshed)> Open(WidgetSource<TState>.State source,
        RhinoDoc document, IO<(Widget Widget, WidgetState<TState> State)> defined, WidgetNeeds needs, IO<Unit> retire)
        => Scopes.Serialized<(ShownWidget Shown, IO<Unit> Refreshed)>(serialize =>
           from first in defined
           from presence in source.Presence
           from palette in Paletted
           let host = new OverlayHost<TState>(source, document, defined, first.Widget, presence, palette)
           from removed in Scopes.Released(host.CancelDrag.Ensuring(host.Removed.Ensuring(host.Disposed)))
           from pointed in host.Pointed
           from escaped in source.Host is WidgetHost.Drawn ? unitIO : HeldKeys.Escaped.Within(_ => host.CancelDrag)
           from added in host.Added
           from drawn in source.Host is WidgetHost.Drawn
               ? unitIO
               : new ViewConduit(
                   new ConduitChannel.Drawn(FrameStage.Overlay, args => host.Draw(args, complete: false)),
                   new ConduitChannel.Drawn(FrameStage.Foreground, args => host.Draw(args, complete: true))).Enable(new Redraw.Overlays())
           select ((new ShownWidget(IO.lift(() => host.Bounds).OnMainThread, needs) {
               Targets = IO.lift(() => host.Shown.Targets(host.Scope)),
               Defined = IO.lift(() => host.Shown),
               Painted = pipeline => IO.lift(() => host.Paint(pipeline)),
               Pressed = (doc, viewport, at) => host.Hit(viewport, new Point2d(at.X, at.Y), viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d)
                   .Match(Some: hit => host.Run(doc, hit.Part, hit.Surface), None: static () => unitIO),
           }, serialize(host.Refreshed >> retire)), unitIO));

    private static IO<Func<ThemeKey, Fin<Unicolour>>> Paletted
        => RhinoTheme.HostPalette.Map(static palette => (Func<ThemeKey, Fin<Unicolour>>)(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key))));

    private bool Global => _source.Host is WidgetHost.Overlay { Document.IsNone: true };

    private IO<Unit> Registered(UserInterfaceObjectBase item, Guid group)
        => Calls.Accepted(() => Global ? item.RegisterForAllDocuments() : _document.ViewUserInterface.Add(item, group));

    private Unit Unregistered(Guid group, Seq<UserInterfaceObjectBase> items)
        => Global ? items.Iter(static item => item.Unregister()) : ignore(_document.ViewUserInterface.RemoveByGroupId(group));

    private IO<Unit> Pointed
        => _source.Host is WidgetHost.Drawn ? unitIO
            : IO.lift(Guid.NewGuid).Bind(group => Scopes.Acquired(
                IO.lift(() => new PartControl(this) {
                    BoundToActiveView = _source.Host is WidgetHost.Overlay { View: ViewScope.Active },
                    DisplayOrder = 1,
                }).Bind(control => Registered(control, group).Map(_ => control)),
                control => IO.lift(() => Unregistered(group, Seq<UserInterfaceObjectBase>(control))).OnMainThread)).Map(unit).OnMainThread;

    private IO<Unit> Added
        => _source.Host is WidgetHost.Drawn || Presence is not { Visible: true, Enabled: true }
            ? unitIO
            : (from grips in IO.lift(() => Shown.Parts.Filter(part => part.Viewport.IsNone && Live(part))
                   .Choose(part => Gripped(part).Map(grip => (Grip: grip, Part: part))).Strict())
               from gripped in _grips.SwapIO(_ => grips)
               from registered in Calls.Each(grips.Map(row => Registered(row.Grip, _group)))
               select unit).OnMainThread;

    private IO<Unit> Removed
        => (from grips in IO.lift(() => _grips.Value)
            from cleared in _grips.SwapIO(static _ => [])
            from removed in IO.lift(() => Unregistered(_group, grips.Map(static row => (UserInterfaceObjectBase)row.Grip)))
            select removed).OnMainThread;

    private IO<Unit> Disposed => Retired(static _ => false).OnMainThread;

    private IO<Unit> Retired(Func<DisplayImage, bool> kept)
        => from bitmaps in IO.lift(() => _bitmaps.Value)
           let retired = toSeq(bitmaps.AsIterable()).Filter(row => !kept(row.Key)).Strict()
           from pruned in _bitmaps.SwapIO(held => held.RemoveRange(retired.Map(static row => row.Key)))
           from released in IO.lift(() => retired.Map(static row => row.Value).Filter(static held => held.IsValueCreated)
               .Map(static held => held.Value).Somes().Iter(static bitmap => bitmap.Dispose()))
           select released;

    internal IO<Unit> Refreshed
        => (from held in _defined
            from presence in _source.Presence
            from palette in Paletted
            let wasInteractive = Presence is { Visible: true, Enabled: true }
            from installed in _current.SwapIO(_ => Held(_document, held.Widget, presence, palette))
            let images = toHashSet(held.Widget.Parts.Bind(static part => part.Primitives).Choose(static primitive => Optional(primitive as Primitive.Image)).Map(static image => image.Of))
            from retired in Retired(images.Contains)
            from blurred in when(!presence.Visible || !presence.Enabled, CancelDrag >> IO.lift(() => Hovered(None))).As()
            from placed in _source.Host is WidgetHost.Drawn
                ? unitIO
                : (presence is { Visible: true, Enabled: true } && _pressed.Value.IsSome
                    ? unitIO
                    : (wasInteractive ? Removed : unitIO) >> Added) >> IO.lift(() => _document.Views.Redraw(deferred: true))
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

    private IO<Unit> Moved(WidgetPart part, Point3d to, EditPhase phase)
        => phase == EditPhase.Commit
            ? when(Matches(_pressed.Value, part), _source.Together(part.Moved(Scope, to, phase))
                .Catch(error => CancelDrag >> IO.fail<Unit>(error)).Ensuring(_pressed.SwapIO(static _ => None).Map(unit))).As()
            : when(Live(part), _pressed.SwapIO(_ => Some(part)).Bind(_ => _source.Together(part.Moved(Scope, to, phase)))).As();

    private IO<Unit> CancelDrag
        => (from pressed in _pressed.ValueIO
            from canceled in pressed.Traverse(part => _source.Together(part.Moved(Scope, part.Anchor(Scope), EditPhase.Cancel))).As()
                .Ensuring(_pressed.SwapIO(static _ => None).Map(unit))
            select unit).OnMainThread;

    // --- [INPUT]

    private bool Live(WidgetPart part)
        => Presence is { Visible: true, Enabled: true } && part.Input is not PartInput.Passive
            && part.Enabled && part.Group.ForAll(static group => group.Enabled) && part.Shown.ForAll(shown => shown.Value(Scope) > 0d);

    private sealed record PickedPart(WidgetPart Part, double Distance, double Depth, Option<Point3d> Surface = default);

    private Option<PickedPart> Hit(RhinoViewport viewport, Point2d at, double dpi)
        => !Shows(viewport) || Presence is not { Visible: true, Enabled: true } ? None
            : toSeq(Shown.Parts.Filter(part => part.Viewport.ForAll(viewport.Id.Equals) && Live(part))
                .Choose(part => Pick(part, viewport, at, dpi))
                .OrderBy(static row => row.Surface.IsSome)
                .ThenByDescending(static row => row.Part.Rank.IfNone(0))
                .ThenBy(static row => row.Distance)
                .ThenBy(static row => row.Depth))
                .Head;

    private Option<PickedPart> Pick(WidgetPart part, RhinoViewport viewport, Point2d pointer, double dpi)
        => Placed(part, Scope, viewport, dpi).ToOption().Bind(placed => {
            WidgetStyle style = Styles[part.Role, part.Series].Combine(part.Style);
            ScalarScope scope = Scope with { Proximity = at => viewport.WorldToClient(at.Anchor(Scope)).DistanceTo(pointer) / dpi };
            Point2d Client(Point3d point) => viewport.WorldToClient(placed * point);
            Point3d anchor = Anchor(part, scope, placed);
            double Distance(Point2d first, Point2d last) {
                Vector2d segment = last - first;
                double length = segment.SquareLength;
                return length > 0d
                    ? pointer.DistanceTo(first + segment * double.Clamp(Vector2d.Multiply(pointer - first, segment) / length, 0d, 1d))
                    : pointer.DistanceTo(first);
            }

            double Along(Primitive.Path path) {
                Seq<Point2d> points = Closed(path.Through.Map(point => point.Value(scope)), path.Closed).Map(Client).Strict();
                return points.Zip(points.Tail, Distance).Fold(double.PositiveInfinity, double.Min);
            }

            Option<Point3d> Intersected(Plane plane) {
                Line ray = viewport.ClientToWorld(pointer);
                return Rhino.Geometry.Intersect.Intersection.LinePlane(ray, plane, out double t) && t is >= 0d and <= 1d
                    ? Some(ray.PointAt(t)) : None;
            }

            Option<Point3d> Interior(Primitive.Path path) {
                Seq<Point3d> corners = Closed(path.Through.Map(point => placed * point.Value(scope)), path.Closed).Strict();
                Seq<Point2d> points = corners.Map(viewport.WorldToClient).Strict();
                int crossings = points.Zip(points.Tail, (a, b) => (a.Y > pointer.Y) != (b.Y > pointer.Y)
                    && pointer.X < a.X + (b.X - a.X) * (pointer.Y - a.Y) / (b.Y - a.Y)).Count(static crossed => crossed);
                return crossings % 2 is 1 && Plane.FitPlaneToPoints(corners, out Plane plane) is PlaneFitResult.Success
                    ? Intersected(plane) : None;
            }

            double Around(Primitive.Sector sector) {
                Arc arc = sector.Swept(scope);
                Plane plane = arc.Plane;
                return arc.IsValid && plane.Transform(placed) && placed.TryGetInverse(out Transform local)
                    ? Intersected(plane).Map(hit => pointer.DistanceTo(Client(arc.ClosestPoint(local * hit)))).IfNone(double.PositiveInfinity)
                    : double.PositiveInfinity;
            }

            bool clear = Colored(style.Fill, scope).Exists(static fill => fill.A is 0)
                && Colored(style.Stroke, scope).Exists(static stroke => stroke.A is 0);
            Option<Point3d> surface = clear && part.Primitives is [Primitive.Path { Degree: 1, Closed: true, Fill.IsNone: true } outline]
                ? Interior(outline) : None;
            double Gap(Primitive primitive) => primitive switch {
                Primitive.Path { Degree: 1 } path when path.Through.Count > 1 => Along(path),
                Primitive.Geometry { Value: Rhino.Geometry.Point point } => pointer.DistanceTo(Client(point.Location)),
                Primitive.Grip grip => pointer.DistanceTo(Client(grip.At.Value(scope))),
                Primitive.Sector sector => Around(sector),
                Primitive.Path or Primitive.Geometry or Primitive.Built or Primitive.Samples or Primitive.Ruler or Primitive.Shape or Primitive.Label
                    or Primitive.Field or Primitive.Burst or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Object or CameraPicture
                    => double.PositiveInfinity,
            };
            double distance = part.Primitives.Fold(part.Primitives.Exists(static primitive => primitive is Primitive.Sector)
                ? double.PositiveInfinity : viewport.WorldToClient(anchor).DistanceTo(pointer),
                (nearest, primitive) => double.Min(nearest, Gap(primitive)));
            double radius = style.PickboxRadius.Map(radius => radius * Scale).IfNone(ModelAidSettings.MousePickboxRadius) * dpi;
            return Conversions.Present((surface.IsSome || distance <= radius) && Revealed(part, style, scope),
                new PickedPart(part, distance, (anchor - viewport.CameraLocation) * viewport.CameraDirection, surface));
        });

    private Unit Hovered(Option<WidgetPart> part) {
        _hovered.Swap(_ => part);
        Option<Key> key = part.Bind(static held => held.HoverKey);
        return key == _source.ObservedHover.Value ? unit : ignore(_source.ObservedHover.Swap(_ => key));
    }

    private IO<Unit> Run(RhinoDoc doc, WidgetPart part, Option<Point3d> surface)
        => (from pressed in _pressed.SwapIO(_ => Some(part))
            let prompt = (part.Tooltip | part.Input.Held.Map(static bound => bound.Name)).IfNone(typeof(TState).Name)
            from ran in part.Input switch {
                PartInput.Press { Run: var edit } => edit.Ran([], surface.IfNone(() => part.Anchor(Scope))),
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
        => !Presence.Visible ? BoundingBox.Empty : Shown.Parts.Filter(part => part.Shown.ForAll(shown => shown.Value(Scope) > 0d))
            .Fold(BoundingBox.Empty, (box, part) => BoundingBox.Union(box, part.Placed(Scope).Map(moved =>
                part.Frame is PartFrame.Model
                    ? new BoundingBox(part.Primitives.Bind(primitive => primitive.Positions(Scope)).Map(place => moved * place))
                    : new BoundingBox(moved * Point3d.Origin, moved * Point3d.Origin)).IfFail(BoundingBox.Empty)));

    private Fin<Transform> Placed(WidgetPart part, ScalarScope scope, RhinoViewport viewport, double dpi)
        => part.Placed(scope).Bind(Fin<Transform> (Transform model) => (part.Frame, Origin: model * Point3d.Origin) switch {
            (PartFrame.Model, _) => model,
            (PartFrame.Sized or PartFrame.Facing, var origin) when (!viewport.IsPerspectiveProjection || (origin - viewport.CameraLocation) * viewport.CameraDirection > 0d)
                && viewport.GetWorldToScreenScale(origin, out double pixels) && pixels > 0d
                => (part.Frame is PartFrame.Facing ? Transform.PlaneToPlane(Plane.WorldXY, new Plane(origin, viewport.CameraX, viewport.CameraY)) : model)
                    * Transform.Scale(Point3d.Origin, Scale * dpi / pixels),
            (PartFrame.Sized or PartFrame.Facing, _) => Fault.Of(RhinoReason.Unavailable, viewport.Id),
        });

    private static Point3d Anchor(WidgetPart part, ScalarScope scope, Transform placed)
        => placed * part.Primitives.Filter(static primitive => primitive is not Primitive.Geometry)
            .Bind(primitive => primitive.Positions(scope)).Head.IfNone(Point3d.Origin);

    private bool Shows(RhinoViewport viewport)
        => Optional(viewport.ParentView).Exists(view => _source.Host is WidgetHost.Overlay overlay
            ? overlay.Document.ForAll(held => view.Document?.RuntimeSerialNumber == held.RuntimeSerialNumber)
                && overlay.Viewports.ForAll(shows => shows(view))
                && (overlay.View switch {
                    ViewScope.Every => true,
                    ViewScope.Active or ViewScope.One { Target: ViewportTarget.Active } => view.Document?.Views.ActiveView?.ActiveViewportID == viewport.Id,
                    ViewScope.One { Target: ViewportTarget.Id { ViewportId: var id } } => id == viewport.Id,
                    ViewScope.One { Target: ViewportTarget.Serial { ViewSerial: var serial } } => serial == view.RuntimeSerialNumber && viewport.Id == view.MainViewport.Id,
                    ViewScope.One { Target: ViewportTarget.Named { Name: var name } } =>
                        viewport.Id == view.MainViewport.Id && string.Equals(viewport.Name, name, StringComparison.OrdinalIgnoreCase),
                    ViewScope.One { Target: ViewportTarget.Detail { Object: var owner, Layout: var layout } } =>
                        view is RhinoPageView page && layout.ForAll(id => id == page.MainViewport.Id)
                        && view.Document?.Objects.FindId(owner) is DetailViewObject detail && detail.ParentPageView?.MainViewport.Id == page.MainViewport.Id
                        && viewport.Id == (detail.IsActive ? page.ActiveViewportID : detail.DetailGeometry.Viewport.Id),
                })
            : view.Document?.RuntimeSerialNumber == _document.RuntimeSerialNumber);

    private void Draw(DrawEventArgs args, bool complete)
        => ignore(FrameStage.Completes(args.Display) == complete && Shows(args.Viewport) ? Paint(args.Display) : unit);

    private Unit Paint(DisplayPipeline pipeline)
        => !Presence.Visible || (FrameStage.Completes(pipeline) && !Shown.Output) ? unit
            : Painted(pipeline, Styles, Scope with {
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
        => (from moved in Placed(part, Scope, pipeline.Viewport, pipeline.DpiScale).ToOption()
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
            .Iter(row => Placed(row.Part, scope, pipeline.Viewport, pipeline.DpiScale).Iter(moved => {
                WidgetStyle style = Stated(row.Part, row.Style, scope);
                Color stroke = Colored(style.Stroke, scope).IfNone(Color.Black);
                int width = (int)double.Max(1d, style.Width.Map(held => held.Value(scope)).IfNone(1d) * style.WidthFactor.IfNone(1d) * pipeline.DpiScale * Scale);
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
            Primitive.Geometry { Display: rhino_geometry_display.faces } geometry => Colored(style.Fill, scope)
                .Filter(static color => color.A > 0).Iter(color => DrawFaces(pipeline, moved, geometry, color, style, scope)),
            Primitive.Geometry { Display: rhino_geometry_display.silhouette } => unit,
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

    private static Unit DrawFaces(DisplayPipeline pipeline, Transform moved, Primitive.Geometry shape, Color color, WidgetStyle style, ScalarScope scope) {
        double opacity = color.A / (double)byte.MaxValue * double.Clamp(style.Opacity.Map(held => held.Value(scope)).IfNone(1d), 0d, 1d);
        bool tested = !style.Depth.Exists(static depth => depth == WidgetDepth.Overlay);
        using Rhino.DocObjects.Material material = new() {
            DiffuseColor = shape.Texture.IsSome ? Color.White : Color.FromArgb(color.R, color.G, color.B),
            Transparency = 1d - opacity,
            Shine = shape.Material.Map(static finish => (float)finish.Gloss * Rhino.DocObjects.Material.MaxShine).IfNone(0d),
            DisableLighting = shape.Material.Match(Some: static finish => !finish.Lit, None: () => shape.Texture.IsSome),
        };
        _ = shape.Texture.Exists(material.SetBitmapTexture);
        using DisplayMaterial display = new(material);
        using Brep? converted = shape.Value switch {
            Extrusion extrusion => extrusion.ToBrep(splitKinkyFaces: true),
            Surface surface => surface.ToBrep(),
            _ => null,
        };
        return DrawState.Within([new DrawState.Testing(tested), new DrawState.Writing(tested && opacity >= 1d), new DrawState.Model(moved)], active => shape.Value switch {
            Mesh mesh => fun(() => active.DrawMeshShaded(mesh, display))(),
            SubD subd => fun(() => active.DrawSubDShaded(subd, display))(),
            Brep brep => fun(() => active.DrawBrepShaded(brep, display))(),
            _ when converted is not null => fun(() => active.DrawBrepShaded(converted, display))(),
            _ => unit,
        })(pipeline).ThrowIfFail();
    }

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

    private Unit Dotted(DisplayPipeline pipeline, Point3d at, WidgetStyle style, Color stroke, ScalarScope scope)
        => fun(() => pipeline.DrawPoint(at, style.Point.IfNone(PointStyle.RoundControlPoint), stroke,
            Colored(style.Fill, scope).IfNone(Color.Transparent),
            (float)style.Extent.Map(held => held.Value(scope)).IfNone(3d),
            (float)style.Width.Map(held => held.Value(scope)).IfNone(1d),
            (float)style.Inner.Map(held => held.Value(scope)).IfNone(0d),
            style.PointRotation.IfNone(0f), diameterIsInPixels: true, autoScaleForDpi: true))();

    private Unit Pinned(DisplayPipeline pipeline, Point3d at, Primitive.Grip grip, WidgetStyle style, Color stroke, ScalarScope scope)
        => fun(() => pipeline.DrawPoint(
            at,
            grip.Point.IfNone(style.Point.IfNone(PointStyle.RoundControlPoint)),
            stroke,
            Colored(style.Fill, scope).IfNone(Color.White),
            grip.Radius.Map(static radius => 2f * radius).IfNone((float)style.Extent.Map(held => held.Value(scope)).IfNone(3d)),
            grip.Stroke.IfNone(1f),
            0f,
            grip.Rotation is 0d ? style.PointRotation.IfNone(0f) : (float)grip.Rotation,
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
                var (start, end) when double.IsFinite(start) && double.IsFinite(end) => ruler.Rail.OnCurve(scope, curve => Shares(Samples)
                    .Map(share => ruler.Rail.Located(scope, curve, double.Lerp(start, end, share)).Map(frame => moved * frame.Origin))
                    .Traverse(static at => at).As()
                    .Map(rail => fun(() => pipeline.DrawPolyline(rail, stroke, width))().Return(Ticked(pipeline, moved, ruler, style, stroke, (start, end), rail, curve, scope))))
                    .IfFail(unit),
                _ => unit,
            };

    private Unit Ticked(DisplayPipeline pipeline, Transform moved, Primitive.Ruler ruler,
        WidgetStyle style, Color stroke, (double From, double To) span, Seq<Point3d> rail, Curve curve, ScalarScope scope) {
        bool scaled = pipeline.Viewport.GetWorldToScreenScale(rail[rail.Count / 2], out double pixels) && pixels > 0d;
        double perValue = double.Abs(span.To - span.From) switch {
            > 0d and var values => rail.Zip(rail.Tail, static (first, second) => first.DistanceTo(second)).Sum(static step => step) / values * pixels,
            _ => double.PositiveInfinity,
        };
        return scaled
            ? Graduated(ruler, perValue, ruler.TickSpacing * pipeline.DpiScale)
                .Map(ticks => Marked(pipeline, moved, ruler, ticks, Graduated(ruler, perValue, ruler.Spacing * pipeline.DpiScale), span, pipeline.DpiScale / pixels,
                    style, stroke, curve, scope))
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
            (double From, double To) span, double perPoint, WidgetStyle style, Color stroke, Curve curve, ScalarScope scope)
        => (graduation.Marks.IsEmpty ? Stepped(graduation.Step, span) : graduation.Marks.Map(mark => mark.Value(scope)))
            .Map(value => (Value: value, Major: labels.Exists(label => Carries(label, value, scope))))
            .Iter(mark => ignore(ruler.Rail.Located(scope, curve, mark.Value).Map(frame => (At: moved * frame.Origin, Across: Across(pipeline, moved, frame))).Map(tick =>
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
        => _bitmaps.Value.Find(image)
            .IfNone(() => _bitmaps.Swap(held => held.TryAdd(image, new Lazy<Option<DisplayBitmap>>(() => Pictured(image))))[image])
            .Value;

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
        private Option<(Guid Viewport, WidgetPart Part)> _armed;
        private Option<(Guid Viewport, WidgetPart Part)> _submitted;

        private Option<(Guid Viewport, WidgetPart Part, Option<Point3d> Surface)> Target(MouseState mouse)
            => from viewport in Optional(mouse.View?.ActiveViewport)
               let at = mouse.DeviceLocation
               from pick in host.Hit(viewport, new Point2d(at.X, at.Y), mouse.DpiScale)
               select (viewport.Id, pick.Part, pick.Surface);

        protected override bool IsMouseOver(MouseState mouse) {
            Option<WidgetPart> target = Target(mouse).Map(static hit => hit.Part);
            Tooltip = Conversions.Unset(target.Bind(static part => part.Tooltip | part.Input.Held.Bind(static bound => bound.Text)));
            return host.Hovered(target).Return(target.IsSome);
        }

        protected override void OnMouseLeave(MouseState mouse) {
            _armed = None;
            ignore(host.Hovered(None));
        }

        protected override void OnMouseDown(MouseState mouse)
            => _armed = (mouse.Button is MouseButton.Left ? Target(mouse) : None).Bind(hit => hit.Part.Input is PartInput.Press or PartInput.Choose
                ? Some((hit.Viewport, hit.Part))
                : Submit(mouse, (hit.Viewport, hit.Part)).Return(Option<(Guid Viewport, WidgetPart Part)>.None));

        protected override void OnMouseUp(MouseState mouse) {
            Option<(Guid Viewport, WidgetPart Part)> down = _armed;
            _armed = None;
            down.Filter(ticket => Target(mouse).Exists(hit => hit.Viewport == ticket.Viewport && ticket.Part.SharesTarget(hit.Part)))
                .Iter(ticket => Submit(mouse, ticket));
        }

        private Unit Submit(MouseState mouse, (Guid Viewport, WidgetPart Part) ticket) {
            _submitted = Some(ticket);
            RunCommand(mouse);
            return unit;
        }

        protected override Result OnRunCommand(RhinoDoc doc, RunMode mode, MouseState mouse) {
            Option<(Guid Viewport, WidgetPart Part)> submitted = _submitted;
            _submitted = None;
            return submitted.Bind(ticket => Target(mouse).Filter(hit => hit.Viewport == ticket.Viewport && ticket.Part.SharesTarget(hit.Part))).Match(
                Some: hit => Session.Run(host.Run(doc, hit.Part, hit.Surface)).Match(Succ: static _ => Result.Success, Fail: static _ => Result.Failure),
                None: static () => Result.Nothing);
        }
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
            drag.Motions.Choose(static motion => Optional(motion as Motion.Along)).Head
                .Iter(along => ignore(along.Rail.OnCurve(host.Scope, curve => Fin.Succ(fun(() => Constrain(curve))()))));
        }

        protected override void OnDrag(Point3d newLocation, MouseState mouse)
            => ignore(Session.Run(IO.lift(fun(() => base.OnDrag(newLocation, mouse))).Bind(_ => _host.Moved(_part, GripLocation, EditPhase.Preview))));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(_host.Moved(_part, GripLocation, EditPhase.Commit)));
    }
}
