using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.UI;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PickMoment { Press, Release }

public enum WindowShape { Point, Rectangle, SolidRectangle }

public enum MouseEventKind { Move, EndMove, Down, EndDown, Up, EndUp, DoubleClick, Enter, Hover, Leave }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ViewFrame(ViewportTarget Viewport, Plane ConstructionPlane) {
    public Vector3d Direction { get; init; }

    internal static ViewFrame Of(RhinoViewport viewport) => new(new ViewportTarget.Id(viewport.Id), viewport.ConstructionPlane()) { Direction = viewport.CameraDirection };
}

public sealed record FaceHit(RhinoObject Object, ComponentIndex Face, Plane Frame) {
    public Option<Plane> Plane { get; init; }

    public Point3d At => Frame.Origin;

    internal Option<FaceHit> Landed(Point3d point, double tolerance)
        => Conversions.Present(At.DistanceTo(point) <= tolerance, this with { Frame = Frame with { Origin = point }, Plane = Plane.Map(held => held with { Origin = point }) });

    internal static Option<FaceHit> Of(ObjRef reference, Point3d near, double tolerance)
        => from found in Optional(reference.Object())
           from face in Optional<GeometryBase>(reference.Face()) | Optional(reference.Geometry())
           from frame in Framed(face, near)
           select new FaceHit(found, reference.GeometryComponentIndex, frame) { Plane = Planar(face, frame.Origin, tolerance).Map(held => held with { Origin = frame.Origin }) };

    internal static Option<Rhino.Geometry.Plane> Framed(GeometryBase geometry, Point3d at)
        => geometry switch {
            Curve curve => curve.ClosestPoint(at, out double t) && curve.FrameAt(t, out Rhino.Geometry.Plane frame) ? Some(frame) : None,
            BrepFace face => face.ClosestPoint(at, out double u, out double v) && face.FrameAt(u, v, out Rhino.Geometry.Plane frame)
                ? Some(face.OrientationIsReversed ? Flipped(frame) : frame)
                : None,
            Surface surface => surface.ClosestPoint(at, out double u, out double v) && surface.FrameAt(u, v, out Rhino.Geometry.Plane frame) ? Some(frame) : None,
            Brep brep => brep.ClosestPoint(at, out Point3d _, out ComponentIndex component, out double _, out double _, 0d, out Vector3d _)
                    && component.ComponentIndexType is ComponentIndexType.BrepFace
                ? Framed(brep.Faces[component.Index], at)
                : None,
            Mesh mesh => Optional(mesh.ClosestMeshPoint(at, 0d)).Map(found => new Rhino.Geometry.Plane(found.Point, mesh.NormalAt(found))),
            _ => None,
        };

    private static Option<Rhino.Geometry.Plane> Planar(GeometryBase face, Point3d at, double tolerance)
        => face switch {
            BrepFace held when held.TryGetPlane(out Rhino.Geometry.Plane plane, tolerance) => Some(held.OrientationIsReversed ? Flipped(plane) : plane),
            Surface held when held.TryGetPlane(out Rhino.Geometry.Plane plane, tolerance) => Some(plane),
            Mesh held => Optional(held.ClosestMeshPoint(at, 0d)).Map(found => held.Faces[found.FaceIndex])
                .Map(corners => (Corners: corners, Plane: new Rhino.Geometry.Plane(held.Vertices[corners.A], held.Vertices[corners.B], held.Vertices[corners.C])))
                .Filter(row => row.Corners.IsTriangle || double.Abs(row.Plane.DistanceTo(held.Vertices[row.Corners.D])) <= tolerance)
                .Map(static row => row.Plane),
            _ => None,
        };

    private static Rhino.Geometry.Plane Flipped(Rhino.Geometry.Plane plane) => new(plane.Origin, plane.YAxis, plane.XAxis);
}

public sealed record PointMove(Point3d At, Option<PointSnap> Snap, ViewFrame View, HeldKey Keys, Option<double> Typed) {
    private const HeldKey Pressed = HeldKey.Shift | HeldKey.LeftButton | HeldKey.RightButton | HeldKey.MiddleButton;

    public Option<FaceHit> Face { get; init; }
    public Option<Plane> Frame { get; init; }

    internal static IO<PointMove> Of(GetPointMouseEventArgs args, Option<PointSnap> snap, Option<FaceHit> face)
        => from held in HeldKeys.Read
           from typed in IO.lift(() => args.Source.NumberPreview(out double number) ? Some(number) : Option<double>.None)
           select new PointMove(
               face.Map(static hit => hit.At).IfNone(args.Point),
               snap,
               ViewFrame.Of(args.Viewport),
               (held & ~Pressed)
                   | (args.ShiftKeyDown ? HeldKey.Shift : HeldKey.None)
                   | (args.LeftButtonDown ? HeldKey.LeftButton : HeldKey.None)
                   | (args.RightButtonDown ? HeldKey.RightButton : HeldKey.None)
                   | (args.MiddleButtonDown ? HeldKey.MiddleButton : HeldKey.None),
               typed) { Face = face };
}

public sealed record PointPick(Point3d Point, LengthUnit Unit, Option<ViewFrame> View) {
    public Option<Point3d> Base { get; init; }
    public Option<ObjRef> On { get; init; }
    public Option<FaceHit> Face { get; init; }
    public Option<PointSnap> Snap { get; init; }
    public Option<Plane> Frame { get; init; }
    public bool GotDefault { get; init; }

    public Option<UnitsNet.Length> FromBase => Base.Map(start => Quantities.From(Point.DistanceTo(start), Unit));

    public Option<Vector3d> Direction => Base.Map(start => Point - start);

    internal static IO<PointPick> Of(GetBaseClass getter, RhinoDoc doc)
        => getter switch {
            GetPoint point =>
                from picked in Picked(point, doc)
                from start in IO.lift(() => Conversions.Present(point.TryGetBasePoint(out Point3d held), held))
                from touched in Products.Acquired(Products.Maybe(() => point.PointOnObject()))
                from snap in PointSnap.Read(point, picked.Point)
                select picked with {
                    Base = start,
                    On = touched,
                    Face = touched.Bind(reference => FaceHit.Of(reference, picked.Point, doc.ModelAbsoluteTolerance)).Bind(hit => hit.Landed(picked.Point, doc.ModelAbsoluteTolerance)),
                    Snap = snap,
                },
            _ => Picked(getter, doc),
        };

    private static IO<PointPick> Picked(GetBaseClass getter, RhinoDoc doc)
        => IO.lift(() => Optional(getter.View()).Map(static view => view.ActiveViewport))
            .Map(viewport => new PointPick(getter.Point(), Viewports.Units(doc, viewport), viewport.Map(ViewFrame.Of)) { GotDefault = getter.GotDefault() });
}

public sealed record WindowPick(Either<System.Drawing.Point, System.Drawing.Rectangle> At, Option<ViewFrame> View);

public sealed record TransformPick(PointPick Pick, Option<Transform> Moved);

public readonly record struct MouseEvent(MouseEventKind Kind, MouseCallbackEventArgs Args);

public sealed record PointRequest : Request<PointPick> {
    public Guide Guide { get; init; } = new();
    public Option<Point3d> Base { get; init; }
    public Option<double> Distance { get; init; }
    public Option<Point3d> Default { get; init; }
    public PickMoment On { get; init; } = PickMoment.Press;
    public Seq<Point3d> SnapPoints { get; init; }
    public Seq<Point3d> ConstructionPoints { get; init; }
    public Option<Func<FaceHit, bool>> Faces { get; init; }
    public Option<Func<PointMove, Widget>> Preview { get; init; }
    public Seq<PointHandler> Handlers { get; init; }
    public bool RedrawsWholeFrame { get; init; }
    public Option<System.Drawing.Color> DrawColor { get; init; }

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<PointPick, IO<T>> answered)
        => Asked(doc, asked, static () => new GetPoint(), static (getter, release) => IO.lift(() => getter.Get(release)),
            (getter, hovered) => new Route<T>(GetResult.Point, Picked(getter, doc, hovered).Bind(answered)));

    internal IO<T> Asked<TGetter, T>(RhinoDoc doc, Asked<T> asked, Func<TGetter> create, Func<TGetter, bool, IO<GetResult>> get, Func<TGetter, Atom<Option<Hover>>, Route<T>> answered)
        where TGetter : GetPoint
        => (from hovered in atomIO(Option<Hover>.None)
            from previewed in Preview.Traverse(preview => Previewed(doc, preview)).As()
            let handlers = Handlers + previewed.ToSeq().Flatten()
            from answer in asked.Run(doc, create, (getter, wake) =>
                    from guided in Guide.Applied(getter, Base)
                    from set in IO.lift(() => Settings.Iter(setting => setting(getter)))
                    from attached in (Faces.IsSome || handlers.Exists(static handler => handler.Hovers)
                        ? handlers.Add(Hovering(doc, handlers.Choose(static handler => handler.Follows)))
                        : handlers).MapM(handler => handler.Attach(getter, hovered, wake))
                    from result in get(getter, On is PickMoment.Release || handlers.Exists(static handler => handler.Releases))
                    select result,
                getter => [answered(getter, hovered)])
            select answer).Bracket();

    internal IO<PointPick> Picked(GetPoint getter, RhinoDoc doc, Atom<Option<Hover>> hovered)
        => from pick in PointPick.Of(getter, doc)
           from last in hovered.ValueIO
           let face = last.Filter(held => held.Pointer.DistanceTo(pick.Point) <= doc.ModelAbsoluteTolerance).Bind(static held => held.Move.Face)
           let point = face.Map(static hit => hit.At).IfNone(pick.Point)
           select pick with { Point = point, Face = face | pick.Face, Frame = Guide.Constraint.Bind(held => held.Frame(point)) };

    private PointHandler Hovering(RhinoDoc doc, Seq<Func<PointMove, IO<Unit>>> follows)
        => PointHandler.Moving((getter, hovered, args) =>
            from move in Moved(doc, getter, args)
            from held in hovered.SwapIO(_ => Some(new Hover(args.Point, move)))
            from followed in follows.MapM(follow => follow(move))
            select unit);

    private IO<PointMove> Moved(RhinoDoc doc, GetPoint getter, GetPointMouseEventArgs args)
        => from snap in PointSnap.Read(getter, args.Point)
           from face in Faces.Traverse(accepts => Picks.Face(args.Viewport, args.WindowPoint).Map(hit => hit
                   .Bind(found => snap.IsNone && Guide.Constraint.IsNone ? Some(found) : found.Landed(args.Point, doc.ModelAbsoluteTolerance))
                   .Filter(accepts)))
               .As()
           from move in PointMove.Of(args, snap, face.Flatten())
           select move with { Frame = Guide.Constraint.Bind(held => held.Frame(move.At)) };

    private Seq<Action<GetPoint>> Settings
        => [
            getter => Base.Iter(point => getter.SetBasePoint(point, showDistanceInStatusBar: true)),
            getter => Distance.Iter(getter.ConstrainDistanceFromBasePoint),
            getter => getter.AddSnapPoints([.. SnapPoints]),
            getter => getter.AddConstructionPoints([.. ConstructionPoints]),
            getter => Default.Iter(getter.SetDefaultPoint),
            getter => getter.FullFrameRedrawDuringGet |= RedrawsWholeFrame || Handlers.Exists(static handler => handler.Redraws),
            getter => DrawColor.Iter(color => getter.DynamicDrawColor = color),
        ];

    private IO<Seq<PointHandler>> Previewed(RhinoDoc doc, Func<PointMove, Widget> preview)
        => from source in IO.lift(static () => StateSource.Held(Option<PointMove>.None))
           from shown in new WidgetDefinition<Option<PointMove>>(state => state.Value.Map(preview).IfNone(Widget.Empty))
               .Show(new WidgetSource<Option<PointMove>>.State(source, new Residence.Drawn(doc)))
           select Seq(
               PointHandler.MouseMove((PointMove move) => source.Write(new Commit<Option<PointMove>>(nameof(Preview), _ => Some(move)))),
               PointHandler.DynamicDraw(args => shown.Draw(args.Display)));
}

public sealed record WindowRequest(WindowShape Shape) : Request<WindowPick> {
    public PointRequest Point { get; init; } = new();

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<WindowPick, IO<T>> answered)
        => Shape switch {
            WindowShape.Point => Point.Asked(doc, asked, static () => new GetPoint(), static (getter, release) => IO.lift(() => getter.Get(release, get2DPoint: true)),
                (getter, _) => new Route<T>(GetResult.Point2d, IO.lift(() => new WindowPick(
                    Left<System.Drawing.Point, System.Drawing.Rectangle>(getter.Point2d()),
                    Optional(getter.View()).Map(static view => ViewFrame.Of(view.ActiveViewport)))).Bind(answered))),
            WindowShape.Rectangle or WindowShape.SolidRectangle => asked.Closed(
                IO.lift(() => (RhinoGet.Get2dRectangle(Shape is WindowShape.SolidRectangle, out System.Drawing.Rectangle rectangle, out RhinoView view), (Rectangle: rectangle, View: view))),
                framed => answered(new WindowPick(
                    Right<System.Drawing.Point, System.Drawing.Rectangle>(framed.Rectangle),
                    Optional(framed.View).Map(static view => ViewFrame.Of(view.ActiveViewport))))),
        };
}

public sealed record TransformRequest(Func<RhinoViewport, PointPick, Transform> Transform, MovedObjects Objects) : Request<TransformPick> {
    public PointRequest Point { get; init; } = new();

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<TransformPick, IO<T>> answered)
        => Objects.Filled.Bind(listed => Point.Asked(doc, asked, () => new TransformGetter(doc, Transform),
                (getter, _) => IO.lift(() => getter.AddTransformObjects(listed)).Map(_ => getter.GetXform()),
                (getter, hovered) => new Route<T>(GetResult.Point, Point.Picked(getter, doc, hovered)
                    .Bind(pick => answered(new TransformPick(pick, Conversions.Present(getter.HaveTransform, getter.Transform)))))))
            .Bracket();
}

public sealed record PointHandler {
    private PointHandler(Func<GetPoint, Atom<Option<Hover>>, PromptWake, IO<Unit>> attach) => Attach = attach;

    internal Func<GetPoint, Atom<Option<Hover>>, PromptWake, IO<Unit>> Attach { get; }

    internal Option<Func<PointMove, IO<Unit>>> Follows { get; private init; }

    internal bool Hovers { get; private init; }

    internal bool Releases { get; private init; }

    internal bool Redraws { get; private init; }

    public static PointHandler MouseMove(Func<PointMove, IO<Unit>> handle) => new(static (_, _, _) => unitIO) { Follows = Some(handle), Hovers = true };

    public static PointHandler MouseMove(Func<GetPointMouseEventArgs, IO<Unit>> handle) => Moving((_, _, args) => handle(args));

    public static PointHandler MouseDown(Func<GetPointMouseEventArgs, IO<Unit>> handle) => Pressing((_, args) => handle(args));

    public static PointHandler MouseDown(Func<GetPointMouseEventArgs, Option<PointSnap>, IO<Unit>> handle)
        => Pressing((getter, args) => PointSnap.Read(getter, args.Point).Bind(snap => handle(args, snap)));

    public static PointHandler DynamicDraw(Func<GetPointDrawEventArgs, Option<PointMove>, IO<Unit>> handle)
        => Drawing((hovered, args) => hovered.ValueIO.Bind(last => handle(args, last.Map(static held => held.Move)))) with { Hovers = true };

    public static PointHandler DynamicDraw(Func<GetPointDrawEventArgs, IO<Unit>> handle) => Drawing((_, args) => handle(args));

    public static PointHandler PostDraw(Func<DrawEventArgs, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<DrawEventArgs>(handler => getter.PostDrawObjects += handler, handler => getter.PostDrawObjects -= handler),
            (_, _, args) => handle(args)) with { Redraws = true };

    internal static PointHandler Moving(Func<GetPoint, Atom<Option<Hover>>, GetPointMouseEventArgs, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<GetPointMouseEventArgs>(handler => getter.MouseMove += handler, handler => getter.MouseMove -= handler),
            (getter, hovered, args) => IO.lift(getter.InterruptMouseMove).Bind(interrupted => unless(interrupted, handle(getter, hovered, args)).As()));

    private static PointHandler Pressing(Func<GetPoint, GetPointMouseEventArgs, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<GetPointMouseEventArgs>(handler => getter.MouseDown += handler, handler => getter.MouseDown -= handler),
            (getter, _, args) => handle(getter, args)) with { Releases = true };

    private static PointHandler Drawing(Func<Atom<Option<Hover>>, GetPointDrawEventArgs, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<GetPointDrawEventArgs>(handler => getter.DynamicDraw += handler, handler => getter.DynamicDraw -= handler),
            (_, hovered, args) => handle(hovered, args));

    private static PointHandler On<TArgs>(Func<GetPoint, HostEvent<TArgs>> source, Func<GetPoint, Atom<Option<Hover>>, TArgs, IO<Unit>> handle)
        => new((getter, hovered, wake) => source(getter).Within(args => handle(getter, hovered, args).Catch(wake.Fail).As()));
}

internal sealed record Hover(Point3d Pointer, PointMove Move);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class TransformGetter(RhinoDoc document, Func<RhinoViewport, PointPick, Transform> transform) : GetTransform {
    public override Transform CalculateTransform(RhinoViewport viewport, Point3d point)
        => transform(viewport, new PointPick(point, Viewports.Units(document, Some(viewport)), Some(ViewFrame.Of(viewport))));
}

internal sealed class MouseHook(Action<MouseEvent> deliver) : MouseCallback {
    protected override void OnMouseMove(MouseCallbackEventArgs e) => Raised(MouseEventKind.Move, e);

    protected override void OnEndMouseMove(MouseCallbackEventArgs e) => Raised(MouseEventKind.EndMove, e);

    protected override void OnMouseDown(MouseCallbackEventArgs e) => Raised(MouseEventKind.Down, e);

    protected override void OnEndMouseDown(MouseCallbackEventArgs e) => Raised(MouseEventKind.EndDown, e);

    protected override void OnMouseUp(MouseCallbackEventArgs e) => Raised(MouseEventKind.Up, e);

    protected override void OnEndMouseUp(MouseCallbackEventArgs e) => Raised(MouseEventKind.EndUp, e);

    protected override void OnMouseDoubleClick(MouseCallbackEventArgs e) => Raised(MouseEventKind.DoubleClick, e);

    protected override void OnMouseEnter(MouseCallbackEventArgs e) => Raised(MouseEventKind.Enter, e);

    protected override void OnMouseHover(MouseCallbackEventArgs e) => Raised(MouseEventKind.Hover, e);

    protected override void OnMouseLeave(MouseCallbackEventArgs e) => Raised(MouseEventKind.Leave, e);

    private void Raised(MouseEventKind kind, MouseCallbackEventArgs args)
        => ignore(Try.lift(() => deliver(new MouseEvent(kind, args))).Run().IfFail(static error => Session.Failed(error, nameof(Pointer.Events))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Pointer {
    public static DocumentEvent<MouseEvent> Events { get; } = new(
        nameof(Events),
        static deliver => Products.Acquired(IO.lift(() => new MouseHook(deliver) { Enabled = true }), static hook => IO.lift(() => hook.Enabled = false).Map(static _ => unit))
            .Map(static _ => unit),
        static raised => Conversions.Serial(raised.Args.View?.Document));

    public static IO<Point2d> Location => IO.lift(static () => MouseCursor.Location);

    public static IO<Unit> Release => Products.Accepted(static () => RhinoApp.ReleaseMouseCapture());

    public static IO<Unit> Tip(Option<string> text) => IO.lift(() => MouseCursor.SetToolTip(Conversions.Unset(text.Map(static held => LocalText.Of(held).Local))));

    public static IO<T> Waiting<T>(IO<T> work) => use(static () => new WaitCursor()).Bind(cursor => IO.lift(cursor.Set).Bind(_ => work)).Bracket();
}
