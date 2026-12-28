using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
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

public sealed record ViewFrame(ViewportTarget Viewport, Plane ConstructionPlane) {
    public Vector3d Direction { get; init; }
    public Space Space { get; init; } = Space.Model;
    public Option<uint> ParentView { get; init; }

    public static ViewFrame Of(RhinoViewport viewport) => new(new ViewportTarget.Id(viewport.Id), viewport.ConstructionPlane()) {
        Direction = -viewport.CameraZ, Space = Viewports.SpaceIn(Some(viewport)),
        ParentView = Optional(viewport.ParentView).Map(static view => view.RuntimeSerialNumber),
    };
}

public sealed record FaceHit(RhinoObject Object, ComponentIndex Face, Plane Frame) {
    internal const ObjectType Faced = ObjectType.Brep | ObjectType.Extrusion | ObjectType.Surface | ObjectType.Mesh | ObjectType.SubD;

    public Option<Plane> Plane { get; init; }
    public PlacedObject Piece { get => field ?? new(Object, Transform.Identity, []); init; }

    public Point3d At => Frame.Origin;
    public (Seq<Guid> Path, ComponentIndex Face) Target => (Piece.Path, Face);
    public Option<Layer> Layer => Optional(Object.Document).Bind(doc => Optional(doc.Layers.FindIndex(Piece.Object.Attributes.LayerIndex)));

    internal Option<FaceHit> Landed(Point3d point, double tolerance)
        => Conversions.Present(point).Filter(held => At.DistanceTo(held) <= tolerance)
            .Map(held => this with { Frame = Frame with { Origin = held }, Plane = Plane.Map(plane => plane with { Origin = held }) });

    [Description("Place of the same piece nearest a point, on whichever of its faces that is")]
    internal Option<FaceHit> Nearest(Point3d near, double tolerance) => Of(Piece, near, tolerance);

    internal static Option<FaceHit> Of(ObjRef reference, Point3d near, double tolerance)
        => Optional(reference.Object()).Bind(found => found is InstanceObject block
            ? toSeq(Instances.Placed(block, reference.GeometryComponentIndex).Filter(static piece => piece.Shows()).Choose(piece => Of(piece, near, tolerance))
                .OrderBy(hit => hit.At.DistanceToSquared(near))).Head
            : from face in Optional<GeometryBase>(reference.Face()) || Optional<GeometryBase>(reference.Trim()?.Face) || Optional<GeometryBase>(reference.Surface())
                  || Optional<GeometryBase>(reference.SubD()) || Optional(reference.Geometry())
              from hit in Sampled(face, near, tolerance, reference.GeometryComponentIndex)
              select new FaceHit(found, hit.Component, hit.Frame) { Plane = hit.Plane });

    private static Option<FaceHit> Of(PlacedObject piece, Point3d near, double tolerance) {
        return (piece.Object.ObjectType & Faced) is ObjectType.None || !piece.Placement.TryGetInverse(out Transform local) ? None
            : Optional(piece.Object.Geometry).Bind(shape => Sampled(shape, local * near, tolerance, ComponentIndex.Unset))
                .Map(hit => new FaceHit(piece.Owner, hit.Component, Placed(hit.Frame)) { Plane = hit.Plane.Map(Placed), Piece = piece });

        Plane Placed(Plane frame) {
            (Point3d origin, Vector3d x, Vector3d y) = (piece.Placement * frame.Origin, piece.Placement * frame.XAxis, piece.Placement * frame.YAxis);
            return piece.Placement.Determinant < 0d ? new Plane(origin, y, x) : new Plane(origin, x, y);
        }
    }

    internal static Option<Plane> Framed(GeometryBase geometry, Point3d at)
        => Sampled(geometry, at, None, ComponentIndex.Unset).Map(static hit => hit.Frame);

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> Sampled(
        GeometryBase geometry, Point3d at, Option<double> tolerance, ComponentIndex component)
        => geometry switch {
            Curve curve when curve.ClosestPoint(at, out double t) && curve.FrameAt(t, out Plane frame)
                => Sample(frame, None, component),
            Surface surface when surface.ClosestPoint(at, out double u, out double v) && surface.FrameAt(u, v, out Plane frame)
                => Sample(Oriented(surface, frame), tolerance.Bind(distance => surface.TryGetPlane(out Plane flat, distance)
                        ? Some(Oriented(surface, flat) with { Origin = frame.Origin }) : None),
                    surface is BrepFace face ? ComponentOf(component, face.ComponentIndex()) : component),
            Brep brep when brep.ClosestPoint(at, out Point3d point, out ComponentIndex nearest, out double _, out double _, 0d, out Vector3d _)
                    && nearest.ComponentIndexType is ComponentIndexType.BrepFace
                => Sampled(brep.Faces[nearest.Index], point, tolerance, ComponentOf(component, nearest)),
            Extrusion extrusion => Extruded(extrusion, at, tolerance, component),
            SubD subd when subd.ClosestPoint(at, out Point3d _, out SubDComponentParameter parameter)
                    && subd.Evaluate(parameter, out Point3d point, out Vector3d normal)
                => Sample(new Plane(point, normal), None, ComponentOf(component, parameter.ActiveFaceId is 0u
                    ? parameter.ComponentIndex : new ComponentIndex(ComponentIndexType.SubdFace, (int)parameter.ActiveFaceId))),
            Mesh mesh => Optional(mesh.ClosestMeshPoint(at, 0d)).Bind(hit => Meshed(mesh, hit, tolerance, component)),
            _ => None,
        };

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> Extruded(
        Extrusion extrusion, Point3d at, Option<double> tolerance, ComponentIndex component) {
        using Surface? wall = component.ComponentIndexType is ComponentIndexType.ExtrusionWallSurface ? extrusion.WallSurface(component) : null;
        return Optional(wall).Bind(held => Sampled(held, at, tolerance, component))
            .IfNone(() => ExtrudedFace(extrusion, at, tolerance, component));
    }

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> ExtrudedFace(
        Extrusion extrusion, Point3d at, Option<double> tolerance, ComponentIndex component) {
        using Brep? brep = extrusion.ToBrep(splitKinkyFaces: false);
        ComponentIndex face = extrusion.GetBrepFormComponentIndex(component);
        return Optional(brep).Bind(held => Sampled(face.ComponentIndexType is ComponentIndexType.BrepFace && face.Index >= 0 && face.Index < held.Faces.Count
                ? held.Faces[face.Index] : held, at, tolerance, component))
            .Map(hit => (hit.Frame, hit.Plane, component));
    }

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> Meshed(
        Mesh mesh, MeshPoint hit, Option<double> tolerance, ComponentIndex component) {
        MeshFace corners = mesh.Faces[hit.FaceIndex];
        Plane flat = new(mesh.Vertices.Point3dAt(corners.A), mesh.Vertices.Point3dAt(corners.B), mesh.Vertices.Point3dAt(corners.C));
        Vector3d normal = mesh.NormalAt(hit);
        return Sample(new Plane(hit.Point, normal.IsValid && !normal.IsZero ? normal : flat.Normal),
            tolerance.Filter(distance => flat.IsValid && (corners.IsTriangle || double.Abs(flat.DistanceTo(mesh.Vertices.Point3dAt(corners.D))) <= distance))
                .Map(_ => flat with { Origin = hit.Point }),
            ComponentOf(component, new ComponentIndex(ComponentIndexType.MeshFace, hit.FaceIndex)));
    }

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> Sample(Plane frame, Option<Plane> plane, ComponentIndex component)
        => Conversions.Present(frame.IsValid, (frame, plane, component));

    private static ComponentIndex ComponentOf(ComponentIndex picked, ComponentIndex nearest)
        => picked.ComponentIndexType is ComponentIndexType.InvalidType or ComponentIndexType.BrepEdge ? nearest : picked;

    private static Plane Oriented(Surface surface, Plane plane)
        => surface is BrepFace { OrientationIsReversed: true } ? new Plane(plane.Origin, plane.YAxis, plane.XAxis) : plane;
}

public sealed record PointMove(Point3d At, Option<PointSnap> Snap, ViewFrame View, HeldKey Keys, Option<double> Typed) {
    private const HeldKey Pressed = HeldKey.Shift | HeldKey.Control | HeldKey.LeftButton | HeldKey.RightButton | HeldKey.MiddleButton;

    public System.Drawing.Point WindowPoint { get; init; }
    internal Option<Point3d> RawPoint { get; init; }

    public Point3d Resolved => RawPoint.IfNone(At);

    public Option<FaceHit> Face { get; init; }
    public Option<Plane> Frame { get; init; }

    internal static IO<PointMove> Of(GetPointMouseEventArgs args, Option<PointSnap> snap)
        => from held in HeldKeys.Read
           from typed in IO.lift(() => args.Source.NumberPreview(out double number) ? Some(number) : Option<double>.None)
           select new PointMove(
               args.Point,
               snap,
               ViewFrame.Of(args.Viewport),
               (held & ~Pressed)
                   | (args.ShiftKeyDown ? HeldKey.Shift : HeldKey.None)
                   | (args.ControlKeyDown ? HeldKey.Control : HeldKey.None)
                   | (args.LeftButtonDown ? HeldKey.LeftButton : HeldKey.None)
                   | (args.RightButtonDown ? HeldKey.RightButton : HeldKey.None)
                   | (args.MiddleButtonDown ? HeldKey.MiddleButton : HeldKey.None),
               typed) { WindowPoint = args.WindowPoint };

    internal PointMove On(Option<FaceHit> face) => this with {
        At = face.Map(static hit => hit.At).IfNone(At),
        Face = face,
        RawPoint = face.Map(_ => Resolved),
    };
}

public sealed record PointPick(Point3d Point, LengthUnit Unit, Option<ViewFrame> View) {
    public Point3d Resolved => RawPoint.IfNone(Point);

    internal Option<Point3d> RawPoint { get; init; }
    public Option<Point3d> Base { get; init; }
    public Option<ObjRef> On { get; init; }
    public Option<FaceHit> Face { get; init; }
    public Option<PointSnap> Snap { get; init; }
    public Option<Plane> Frame { get; init; }
    public Option<System.Drawing.Point> WindowPoint { get; init; }
    public bool GotDefault { get; init; }

    public Option<UnitsNet.Length> FromBase => Base.Map(start => Quantities.From(Point.DistanceTo(start), Unit));

    public Option<Vector3d> Direction => Base.Map(start => Point - start);

    private static Option<RhinoViewport> Main(Option<RhinoView> view)
        => view.Filter(static parent => parent is not RhinoPageView).Map(static parent => parent.MainViewport);

    internal static IO<T> AtResult<T>(RhinoDoc doc, Option<RhinoView> parent, Option<PointMove> last, Option<System.Drawing.Point> window,
        Func<Option<RhinoViewport>, IO<T>> use)
        => last.Filter(move => window == Some(move.WindowPoint) && move.View.ParentView == parent.Map(static view => view.RuntimeSerialNumber) && parent.IsSome)
            .Match(Some: move => Viewports.With(doc, move.View.Viewport, live => use(Some(live.Viewport))),
                None: () => use(Main(parent)));

    internal static IO<PointPick> Of(
        GetPoint getter, RhinoDoc doc, EnvIO scope, Option<PointMove> last, Option<Func<FaceHit, bool>> faces, Guide guide) {
        return from parent in IO.lift(() => Optional(getter.View()))
               let point = getter.Point()
               let gotDefault = getter.GotDefault()
               let client = gotDefault || parent.IsNone ? None : Client(getter.Point2d())
               from picked in AtResult(doc, parent, last, client, viewport => Pick(point, client, gotDefault, viewport))
               select picked;

        IO<PointPick> Pick(Point3d point, Option<System.Drawing.Point> client, bool gotDefault, Option<RhinoViewport> viewport)
            => from touched in gotDefault ? IO.pure(Option<ObjRef>.None) : Scopes.Acquired(Calls.Maybe(() => getter.PointOnObject())).Scoped(Some(scope))
               from snap in gotDefault ? IO.pure(Option<PointSnap>.None) : PointSnap.Read(getter, point, Some(touched))
               let tolerance = Viewports.SpaceIn(viewport) == Space.Page ? doc.PageAbsoluteTolerance : doc.ModelAbsoluteTolerance
               let view = viewport.Map(ViewFrame.Of)
               from face in (from port in viewport from at in client from accepts in faces select (Port: port, At: at, Accepts: accepts)).Match(
                   Some: sample => last.Filter(move => client == Some(move.WindowPoint) && point.IsValid && move.Resolved.DistanceToSquared(point) <= tolerance * tolerance
                           && view.Exists(frame => frame.Viewport == move.View.Viewport) && move.Snap == snap)
                       .Match(Some: move => IO.pure(move.Face), None: () => PickFace(doc, sample.Port, sample.At, point, tolerance, snap,
                           guide.Constraint.IsNone && !getter.NumberPreview(out _), sample.Accepts)),
                   None: () => IO.lift(() => touched.Bind(reference => FaceHit.Of(reference, point, tolerance))
                       .Bind(hit => hit.Landed(point, tolerance)).Filter(hit => faces.ForAll(accepts => accepts(hit)))))
               let at = face.Map(static hit => hit.At).IfNone(point)
               select new PointPick(at, Viewports.Units(doc, viewport), view) {
                   Base = Conversions.Present(getter.TryGetBasePoint(out Point3d start), start),
                   On = touched, Face = face, Snap = snap, WindowPoint = client, GotDefault = gotDefault,
                   RawPoint = Conversions.Present(at != point, point),
                   Frame = guide.Frame(getter, viewport, at),
               };
    }

    internal static Option<System.Drawing.Point> Client(System.Drawing.Point window)
        => Conversions.Present(window.X != RhinoMath.UnsetIntIndex && window.Y != RhinoMath.UnsetIntIndex, window);

    internal static IO<Option<FaceHit>> PickFace(RhinoDoc doc, RhinoViewport viewport, System.Drawing.Point at, Point3d point, double tolerance,
        Option<PointSnap> snap, bool project, Func<FaceHit, bool> accept)
        => IO.lift(() => snap.Bind(static held => held.On).Filter(reference => reference.Document == doc.RuntimeSerialNumber).Bind(source => {
            using ObjRef reference = new(doc, source.ObjectId, source.Component);
            return FaceHit.Of(reference, point, tolerance).Bind(hit => hit.Landed(point, tolerance)).Filter(accept);
        })).Bind(found => found.Match(Some: hit => IO.pure(Some(hit)), None: () => {
            bool unconstrained = project && snap.IsNone && UnderPointer(viewport, at, point);
            return Picks.Face(viewport, at, hit => (unconstrained ? Some(hit) : hit.Landed(point, tolerance)).Filter(accept));
        }));

    private static bool UnderPointer(RhinoViewport viewport, System.Drawing.Point at, Point3d point)
        => Viewports.Project(viewport, point).Exists(sample =>
            sample.Client.DistanceTo(new Point2d(at.X, at.Y)) <= (viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d));
}

public sealed record WindowPick(Either<System.Drawing.Point, System.Drawing.Rectangle> At, Option<ViewFrame> View);

public sealed record TransformPick(PointPick Pick, Option<Transform> Moved);

public sealed record MouseEvent(MouseEventKind Kind, MouseCallbackEventArgs Args) {
    internal Option<(RhinoView View, Guid Viewport, System.Drawing.Point Client)> Sample
        => Optional(Args.View).Map(view => (view, view.ActiveViewportID, Args.ViewportPoint));
}

public sealed record PointRequest : Request<PointPick> {
    public Guide Guide { get; init; } = new();
    public Option<Point3d> Base { get; init; }
    public Option<double> Distance { get; init; }
    public Option<Point3d> Default { get; init; }
    public PickMoment On { get; init; } = PickMoment.Press;
    public Seq<Point3d> SnapPoints { get; init; }
    public Seq<Point3d> ConstructionPoints { get; init; }
    public Seq<PointHandler> Handlers { get; init; }
    public bool RedrawsWholeFrame { get; init; }
    public Option<System.Drawing.Color> DrawColor { get; init; }

    private Option<Func<FaceHit, bool>> Faces { get; init; }

    public PointRequest OnFaces(Func<FaceHit, bool> accepts) => this with { Faces = Some(accepts) };

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<PointPick, IO<T>> answered)
        => IO.env.Bind(scope => Pointed(doc, prompt, static _ => new GetPoint(), static (getter, release) => IO.lift(() => getter.Get(release)),
            (getter, hovered) => (GetResult.Point, Picked(getter, doc, hovered, scope).Bind(answered))));

    internal IO<T> Pointed<TGetter, T>(
        RhinoDoc doc, Prompt<T> prompt, Func<Atom<Option<PointMove>>, TGetter> create, Func<TGetter, bool, IO<GetResult>> get,
        Func<TGetter, Atom<Option<PointMove>>, (GetResult Result, IO<T> Then)> answered, bool needsSamples = false)
        where TGetter : GetPoint
        => atomIO(Option<PointMove>.None).Bind(hovered => prompt.Run(doc, () => create(hovered), (getter, fail) =>
                    from handlers in PointHandler.Ready(doc, Handlers)
                    let samples = needsSamples || Faces.IsSome || handlers.Exists(static handler => handler.Hovers)
                    let release = On is PickMoment.Release || handlers.Exists(static handler => handler.Releases)
                    let listening = handlers.Add(Hovering(doc, handlers.Choose(static handler => handler.Follows), samples))
                        + Conversions.Present(release, PointHandler.Acquiring((active, latest, args) => Sample(doc, active, latest, args, samples).Map(unit))).ToSeq()
                    from based in IO.lift(() => Base.Iter(point => getter.SetBasePoint(point, showDistanceInStatusBar: true)))
                    from retained in Scopes.Released(IO.lift(() => GC.KeepAlive(Guide)))
                    from guided in Guide.Applied(getter, Base)
                    from set in IO.lift(() => {
                        Distance.Iter(getter.ConstrainDistanceFromBasePoint);
                        Conversions.Present(!SnapPoints.IsEmpty, SnapPoints).Iter(points => getter.AddSnapPoints([.. points]));
                        Conversions.Present(!ConstructionPoints.IsEmpty, ConstructionPoints).Iter(points => getter.AddConstructionPoints([.. points]));
                        Default.Iter(getter.SetDefaultPoint);
                        getter.FullFrameRedrawDuringGet |= RedrawsWholeFrame || handlers.Exists(static handler => handler.Redraws);
                        DrawColor.Iter(color => getter.DynamicDrawColor = color);
                    })
                    from attached in listening.Choose(static handler => handler.Attach).IterM(attach => attach(getter, hovered, fail))
                    from result in get(getter, release)
                    select result,
                getter => [answered(getter, hovered)]));

    internal IO<PointPick> Picked(GetPoint getter, RhinoDoc doc, Atom<Option<PointMove>> hovered, EnvIO scope)
        => hovered.ValueIO.Bind(last => PointPick.Of(getter, doc, scope, last, Faces, Guide));

    private PointHandler Hovering(RhinoDoc doc, Seq<Func<PointMove, IO<Unit>>> follows, bool detailed)
        => PointHandler.Moving((getter, hovered, args) =>
            from move in Sample(doc, getter, hovered, args, detailed)
            from followed in follows.IterM(follow => follow(move))
            select unit);

    private IO<PointMove> Sample(RhinoDoc doc, GetPoint getter, Atom<Option<PointMove>> hovered, GetPointMouseEventArgs args, bool detailed)
        => from move in detailed ? (
               from snap in PointSnap.Read(getter, args.Point)
               from sample in PointMove.Of(args, snap)
               from face in Faces.Match(Some: accepts => PointPick.PickFace(doc, args.Viewport, args.WindowPoint, args.Point,
                       sample.View.Space == Space.Page ? doc.PageAbsoluteTolerance : doc.ModelAbsoluteTolerance, snap, Guide.Constraint.IsNone && sample.Typed.IsNone, accepts),
                   None: static () => IO.pure(Option<FaceHit>.None))
               let landed = sample.On(face)
               select landed with { Frame = Guide.Frame(getter, Some(args.Viewport), landed.At) })
               : IO.lift(() => new PointMove(args.Point, None, ViewFrame.Of(args.Viewport), HeldKey.None, None) { WindowPoint = args.WindowPoint })
           from held in hovered.SwapIO(_ => Some(move))
           select move;
}

public sealed record WindowRequest(WindowShape Shape) : Request<WindowPick> {
    public PointRequest Point { get; init; } = new();

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<WindowPick, IO<T>> answered)
        => Shape switch {
            WindowShape.Point => Point.Pointed(doc, prompt, static _ => new GetPoint(), static (getter, release) => IO.lift(() => getter.Get(release, get2DPoint: true)),
                (getter, sampled) => (GetResult.Point2d, sampled.ValueIO.Bind(last => {
                    System.Drawing.Point at = getter.Point2d();
                    return PointPick.AtResult(doc, Optional(getter.View()), last, PointPick.Client(at),
                        viewport => answered(new WindowPick(at, viewport.Map(ViewFrame.Of))));
                }))),
            WindowShape.Rectangle or WindowShape.SolidRectangle => prompt.Run(doc,
                _ => IO.lift(() => (RhinoGet.Get2dRectangle(Shape is WindowShape.SolidRectangle, out System.Drawing.Rectangle rectangle, out RhinoView view),
                    (Rectangle: rectangle, View: view))),
                framed => answered(new WindowPick(
                    framed.Rectangle,
                    Optional(framed.View).Map(static view => ViewFrame.Of(view.MainViewport))))),
        };
}

public sealed record TransformRequest(Func<RhinoViewport, PointPick, Transform> Transform, MovedObjects Objects) : Request<TransformPick> {
    public PointRequest Point { get; init; } = new();

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<TransformPick, IO<T>> answered)
        => IO.env.Bind(scope => Objects.Filled.Bind(listed => Point.Pointed(doc, prompt,
                hovered => new TransformGetter(doc, Point.Guide, Transform, hovered),
                (getter, release) => Got(getter, listed, release),
                (getter, hovered) => (GetResult.Point, Picked(getter, doc, hovered, scope).Bind(answered)),
                needsSamples: true))
            .Bracket());

    private static IO<GetResult> Got(TransformGetter getter, TransformObjectList listed, bool release)
        => IO.lift(() => getter.AddTransformObjects(listed)).Bind(_ => release
            ? Scopes.Changed(() => getter.ObjectList.DisplayFeedbackEnabled, enabled => getter.ObjectList.DisplayFeedbackEnabled = enabled, value: true)
                .Bind(_ => IO.lift(() => getter.Get(onMouseUp: true))).Bracket()
            : IO.lift(getter.GetXform));

    private IO<TransformPick> Picked(TransformGetter getter, RhinoDoc doc, Atom<Option<PointMove>> hovered, EnvIO scope)
        => Point.Picked(getter, doc, hovered, scope).Bind(pick => pick.View.Match(
            Some: view => Viewports.With(doc, view.Viewport, live => IO.lift(() => Transform(live.Viewport, pick)).Map(static moved => Conversions.Present(moved.IsValid, moved))),
            None: () => IO.lift(() => Conversions.Present(getter.HaveTransform && getter.Transform.IsValid, getter.Transform)))
            .Map(moved => new TransformPick(pick, moved)));
}

public sealed record PointHandler {
    internal Option<Func<GetPoint, Atom<Option<PointMove>>, Func<Error, IO<Unit>>, IO<Unit>>> Attach { get; private init; }

    internal Option<Func<PointMove, IO<Unit>>> Follows { get; private init; }

    private Option<Func<RhinoDoc, IO<Seq<PointHandler>>>> Opens { get; init; }

    internal bool Hovers { get; private init; }

    internal bool Releases { get; private init; }

    internal bool Redraws { get; private init; }

    private PointHandler() { }

    internal static IO<Seq<PointHandler>> Ready(RhinoDoc doc, Seq<PointHandler> handlers)
        => handlers.MapM(handler => handler.Opens.Match(Some: open => open(doc).Bind(opened => Ready(doc, opened)), None: () => IO.pure(Seq(handler))))
            .Map(static ready => ready.Bind(identity).Strict());

    public static PointHandler Opened(Func<RhinoDoc, IO<Seq<PointHandler>>> open) => new() { Opens = Some(open) };

    public static PointHandler MouseMove(Func<PointMove, IO<Unit>> handle) => new() { Follows = Some(handle), Hovers = true };

    public static PointHandler MouseMove(Func<GetPointMouseEventArgs, IO<Unit>> handle) => Moving((_, _, args) => handle(args));

    public static PointHandler MouseDown(Func<GetPointMouseEventArgs, IO<Unit>> handle) => Pressing((_, args) => handle(args));

    public static PointHandler MouseDown(Func<GetPointMouseEventArgs, Option<PointSnap>, IO<Unit>> handle)
        => Pressing((getter, args) => PointSnap.Read(getter, args.Point).Bind(snap => handle(args, snap)));

    public static PointHandler DynamicDraw(Func<GetPointDrawEventArgs, Option<PointMove>, IO<Unit>> handle)
        => Drawing((hovered, args) => hovered.ValueIO.Bind(last => handle(args, last))) with { Hovers = true };

    public static PointHandler DynamicDraw(Func<GetPointDrawEventArgs, IO<Unit>> handle) => Drawing((_, args) => handle(args));

    public static PointHandler PostDraw(Func<DrawEventArgs, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<DrawEventArgs>(handler => getter.PostDrawObjects += handler, handler => getter.PostDrawObjects -= handler),
            (_, _, args) => handle(args)) with { Redraws = true };

    public static PointHandler PostDraw(Func<DrawEventArgs, Option<PointMove>, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<DrawEventArgs>(handler => getter.PostDrawObjects += handler, handler => getter.PostDrawObjects -= handler),
            (_, hovered, args) => hovered.ValueIO.Bind(last => handle(args, last))) with { Hovers = true, Redraws = true };

    internal static PointHandler Moving(Func<GetPoint, Atom<Option<PointMove>>, GetPointMouseEventArgs, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<GetPointMouseEventArgs>(handler => getter.MouseMove += handler, handler => getter.MouseMove -= handler),
            (getter, hovered, args) => IO.lift(getter.InterruptMouseMove).Bind(interrupted => unless(interrupted, handle(getter, hovered, args)).As()));

    internal static PointHandler Acquiring(Func<GetPoint, Atom<Option<PointMove>>, GetPointMouseEventArgs, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<GetPointMouseEventArgs>(handler => getter.MouseDown += handler, handler => getter.MouseDown -= handler), handle);

    private static PointHandler Pressing(Func<GetPoint, GetPointMouseEventArgs, IO<Unit>> handle)
        => Acquiring((getter, _, args) => handle(getter, args)) with { Releases = true };

    private static PointHandler Drawing(Func<Atom<Option<PointMove>>, GetPointDrawEventArgs, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<GetPointDrawEventArgs>(handler => getter.DynamicDraw += handler, handler => getter.DynamicDraw -= handler),
            (_, hovered, args) => handle(hovered, args));

    private static PointHandler On<TArgs>(Func<GetPoint, HostEvent<TArgs>> source, Func<GetPoint, Atom<Option<PointMove>>, TArgs, IO<Unit>> handle)
        => new() {
            Attach = Some<Func<GetPoint, Atom<Option<PointMove>>, Func<Error, IO<Unit>>, IO<Unit>>>(
                (getter, hovered, fail) => source(getter).Within(args => IO.lift(() => handle(getter, hovered, args)).Flatten().Catch(fail).As())),
        };
}

internal sealed class TransformGetter(RhinoDoc document, Guide guide, Func<RhinoViewport, PointPick, Transform> transform, Atom<Option<PointMove>> sampled) : GetTransform {
    public override Transform CalculateTransform(RhinoViewport viewport, Point3d point) {
        ViewFrame view = ViewFrame.Of(viewport);
        Option<PointMove> sample = sampled.Value.Filter(move => move.View.Viewport == view.Viewport && move.Resolved == point);
        return transform(viewport, new PointPick(sample.Map(static move => move.At).IfNone(point), Viewports.Units(document, Some(viewport)), Some(view)) {
            Base = Conversions.Present(TryGetBasePoint(out Point3d start), start),
            Face = sample.Bind(static move => move.Face),
            Snap = sample.Bind(static move => move.Snap),
            Frame = sample.Bind(static move => move.Frame) || guide.Frame(this, Some(viewport), point),
            RawPoint = sample.Bind(static move => move.RawPoint),
            WindowPoint = sample.Map(static move => move.WindowPoint),
        });
    }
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

public static partial class Pointer {
    [StructLayout(LayoutKind.Sequential)]
    private readonly record struct ScreenPixel(int X, int Y);

    public static DocumentEvent<MouseEvent> Events { get; } = new(
        nameof(Events),
        static deliver => Scopes.Acquired(IO.lift(() => new MouseHook(deliver) { Enabled = true }).OnMainThread,
            static hook => IO.lift(() => ignore(hook.Enabled = false)).OnMainThread).Map(unit),
        static raised => raised.Sample.Bind(static point => Conversions.Serial(point.View.Document)));

    public static IO<Point2d> Location => IO.lift(static () => MouseCursor.Location).OnMainThread;

    [Description("The viewport under the pointer, a detail before its page, with the pointer in pixels of its view. None where another window or panel lies over it")]
    public static IO<Option<(ViewportRef Row, System.Drawing.Point At)>> Over(RhinoDoc doc)
        => from rows in Viewports.Resolve(doc, new ViewportSet.Every(ViewTypeFilter.All, Details: true))
           from pointer in Location.Map(static at => new ScreenPixel((int)double.Round(at.X), (int)double.Round(at.Y)))
           from found in IO.lift(() =>
               from view in Viewports.Views(rows).Find(view => IsOver(view, pointer))
               let at = view.ScreenToClient(new System.Drawing.Point(pointer.X, pointer.Y))
               from row in rows.Rev().Find(row => row.View.RuntimeSerialNumber == view.RuntimeSerialNumber && row.Viewport.Bounds.Contains(at))
               select (Row: row, At: at))
           select found;

    private static bool IsOver(RhinoView view, ScreenPixel pointer)
        => OperatingSystem.IsMacOS() ? Viewports.Content(view).Bind(Viewports.Viewed).Exists(IsOver)
            : OperatingSystem.IsWindows() && WindowFromPoint(pointer) is var front && (front == view.Handle || IsChild(view.Handle, front) is not 0);

    [SupportedOSPlatform("macos")]
    private static bool IsOver(NSView content)
        => NSEvent.CurrentMouseLocation is var at && content.Window is { } window && NSWindow.WindowNumberAtPoint(at, 0) == window.WindowNumber
            && window.ContentView?.HitTest(window.ConvertPointFromScreen(at))?.IsDescendantOf(content) is true;

    [LibraryImport("user32")]
    [SupportedOSPlatform("windows")]
    private static partial nint WindowFromPoint(ScreenPixel at);

    [LibraryImport("user32")]
    [SupportedOSPlatform("windows")]
    private static partial int IsChild(nint parent, nint window);

    public static IO<Unit> Release => Calls.Accepted(static () => RhinoApp.ReleaseMouseCapture()).OnMainThread;

    public static IO<Unit> Tip(Option<string> text) => IO.lift(() => MouseCursor.SetToolTip(Conversions.Unset(text.Map(static held => LocalText.Of(held).Local)))).OnMainThread;

    public static IO<T> Waiting<T>(IO<T> work)
        => (from cursor in Scopes.Acquired(IO.lift(static () => new WaitCursor()).OnMainThread, static held => IO.lift(held.Dispose).OnMainThread)
            from shown in IO.lift(cursor.Set).OnMainThread
            from result in work
            select result).Bracket();
}
