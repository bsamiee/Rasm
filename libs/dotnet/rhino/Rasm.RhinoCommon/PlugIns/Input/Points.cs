using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.PlugIns.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewFrame(Guid Viewport, Plane ConstructionPlane) {
    public Vector3d Direction { get; init; }
    public Space Space { get; init; } = Space.Model;
    public Option<uint> ParentView { get; init; }

    public static ViewFrame Of(RhinoViewport viewport) => new(viewport.Id, viewport.ConstructionPlane()) {
        Direction = -viewport.CameraZ, Space = Viewports.SpaceIn(Some(viewport)),
        ParentView = Optional(viewport.ParentView).Map(static view => view.RuntimeSerialNumber),
    };
}

public sealed record PointPick(Point3d Point, LengthUnit Unit, Option<ViewFrame> View) {
    private const HeldKey Pressed = HeldKey.Shift | HeldKey.Control | HeldKey.LeftButton | HeldKey.RightButton | HeldKey.MiddleButton;

    internal Option<Point3d> RawPoint { get; init; }
    public Option<Point3d> Base { get; init; }
    public Option<ObjRef> On { get; init; }
    public Option<FaceHit> Face { get; init; }
    public Option<PointSnap> Snap { get; init; }
    public Option<Plane> Frame { get; init; }
    public Option<System.Drawing.Point> WindowPoint { get; init; }
    public HeldKey Keys { get; init; }
    public Option<double> Typed { get; init; }
    public bool GotDefault { get; init; }

    public Point3d Resolved => RawPoint.IfNone(Point);
    public Option<UnitsNet.Length> FromBase => Base.Map(start => Quantities.From(Point.DistanceTo(start), Unit));
    public Option<Vector3d> Direction => Base.Map(start => Point - start);

    // --- [MOUSE_MOVEMENT]

    internal static PointPick Passing(RhinoDoc doc, GetPointMouseEventArgs args)
        => new(args.Point, Viewports.Units(doc, Some(args.Viewport)), ViewFrame.Of(args.Viewport)) { WindowPoint = args.WindowPoint };

    internal static IO<PointPick> Passing(RhinoDoc doc, GetPoint getter, GetPointMouseEventArgs args, Option<Func<FaceHit, bool>> faces, Guide guide)
        => from snap in PointSnap.Read(getter, args.Point)
           from held in HeldKeys.Read
           let pick = Passing(doc, args) with {
               Snap = snap,
               Typed = NumberTyped(getter),
               Base = Started(getter),
               Keys = (held & ~Pressed)
                   | (args.ShiftKeyDown ? HeldKey.Shift : HeldKey.None)
                   | (args.ControlKeyDown ? HeldKey.Control : HeldKey.None)
                   | (args.LeftButtonDown ? HeldKey.LeftButton : HeldKey.None)
                   | (args.RightButtonDown ? HeldKey.RightButton : HeldKey.None)
                   | (args.MiddleButtonDown ? HeldKey.MiddleButton : HeldKey.None),
           }
           from face in faces.Match(
               Some: accepts => Tolerances.Read(doc, Viewports.SpaceIn(args.Viewport)).Bind(tolerance =>
                   pick.FaceUnder(doc, args.Viewport, args.WindowPoint, guide, accepts, tolerance.Absolute)),
               None: static () => IO.pure(Option<FaceHit>.None))
           let landed = pick.Landed(face)
           select landed with { Frame = guide.Frame(getter, Some(args.Viewport), landed.Point) };

    private PointPick Landed(Option<FaceHit> face)
        => face.Match(Some: hit => this with { Point = hit.At, Face = hit, RawPoint = Conversions.Present(hit.At != Point, Point) }, None: () => this);

    // --- [ANSWERS]

    internal static IO<T> Within<T>(RhinoDoc doc, Option<RhinoView> parent, Option<PointPick> last, Option<System.Drawing.Point> window,
        Func<Option<RhinoViewport>, IO<T>> use)
        => last.Filter(move => window.IsSome && window == move.WindowPoint).Bind(static move => move.View)
            .Filter(frame => parent.IsSome && frame.ParentView == parent.Map(static view => view.RuntimeSerialNumber))
            .Match(Some: frame => Viewports.With(doc, frame.Viewport, live => use(Some(live.Viewport))),
                None: () => use(parent.Filter(static view => view is not RhinoPageView).Map(static view => view.MainViewport)));

    internal static IO<PointPick> Of(
        GetPoint getter, RhinoDoc doc, Option<PointPick> last, Option<Func<FaceHit, bool>> faces, Guide guide) {
        return from parent in IO.lift(() => Optional(getter.View()))
               let point = getter.Point()
               let gotDefault = getter.GotDefault()
               let client = gotDefault || parent.IsNone ? None : Client(getter.Point2d())
               from touched in gotDefault ? IO.pure(Option<ObjRef>.None) : Scopes.Acquired(Calls.Maybe(getter.PointOnObject))
               from picked in Within(doc, parent, last, client, viewport => Pick(point, client, gotDefault, viewport, touched))
               select picked;

        IO<PointPick> Pick(Point3d point, Option<System.Drawing.Point> client, bool gotDefault, Option<RhinoViewport> viewport, Option<ObjRef> touched)
            => from snap in gotDefault ? IO.pure(Option<PointSnap>.None) : PointSnap.Read(getter, point, Some(touched))
               from keys in client.IsSome ? HeldKeys.Read : IO.pure(HeldKey.None)
               from tolerance in Tolerances.Read(doc, Viewports.SpaceIn(viewport)).Map(static held => held.Absolute)
               let view = viewport.Map(ViewFrame.Of)
               let pick = new PointPick(point, Viewports.Units(doc, viewport), view) {
                   Base = Started(getter), On = touched, Snap = snap, WindowPoint = client, Keys = keys, Typed = NumberTyped(getter), GotDefault = gotDefault,
               }
               from face in (from port in viewport from at in client from accepts in faces select (Port: port, At: at, Accepts: accepts)).Match(
                   Some: sample => last.Filter(move => move.WindowPoint == client && point.IsValid && move.Resolved.DistanceToSquared(point) <= tolerance * tolerance
                           && move.View.Map(static frame => frame.Viewport) == view.Map(static frame => frame.Viewport) && move.Snap == snap)
                       .Match(Some: move => IO.pure(move.Face), None: () => pick.FaceUnder(doc, sample.Port, sample.At, guide, sample.Accepts, tolerance)),
                   None: () => IO.lift(() => touched.Bind(reference => FaceHit.Of(reference, point, tolerance))
                       .Bind(hit => hit.Landed(point, tolerance)).Filter(hit => faces.ForAll(accepts => accepts(hit)))))
               let landed = pick.Landed(face)
               select landed with { Frame = guide.Frame(getter, viewport, landed.Point) };
    }

    internal static IO<PointPick> Typing(GetBaseClass getter, RhinoDoc doc)
        => getter is GetPoint point
            ? Of(point, doc, None, None, new Guide())
            : IO.lift(() => Optional(getter.View()).Map(static view => view.ActiveViewport)).Map(viewport =>
                new PointPick(getter.Point(), Viewports.Units(doc, viewport), viewport.Map(ViewFrame.Of)) {
                    GotDefault = getter.GotDefault(), WindowPoint = getter.GotDefault() ? None : Client(getter.Point2d()),
                });

    internal static Option<Point3d> Started(GetPoint getter) => Conversions.Present(getter.TryGetBasePoint(out Point3d start), start);

    internal static Option<System.Drawing.Point> Client(System.Drawing.Point window)
        => Conversions.Present(window.X != RhinoMath.UnsetIntIndex && window.Y != RhinoMath.UnsetIntIndex, window);

    private static Option<double> NumberTyped(GetPoint getter) => getter.NumberPreview(out double number) ? Some(number) : None;

    // --- [FACES]

    private IO<Option<FaceHit>> FaceUnder(RhinoDoc doc, RhinoViewport viewport, System.Drawing.Point at, Guide guide, Func<FaceHit, bool> accept, double tolerance)
        => from snapped in IO.lift(() => Snap.Bind(snap => (snap.On || snap.Edge.Map(static row => row.Edge))
               .Filter(source => source.Document == Some(doc.RuntimeSerialNumber)).Bind(source => {
                   Option<int> trim = snap.Edge.Filter(row => row.Edge.ObjectId == source.ObjectId && row.Edge.Document == source.Document).Bind(static row => row.Trim);
                   using ObjRef reference = new(doc, source.ObjectId, PickCapture.ComponentOf(source.Component, trim));
                   return (viewport.ParentView is not { } view || view.ActiveViewportID != viewport.Id || reference.SetSelectionPoint(Point, view))
                       ? FaceHit.Of(reference, Point, tolerance).Bind(hit => hit.Landed(Point, tolerance)).Filter(accept) : None;
               })))
           let unconstrained = guide.Constraint.IsNone && Typed.IsNone && Snap.IsNone && Viewports.Project(viewport, Point).Exists(sample =>
               sample.Client.DistanceTo(new Point2d(at.X, at.Y)) <= (viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d))
           from face in snapped.IsSome ? IO.pure(snapped)
               : Picks.Face(viewport, at, hit => (unconstrained ? Some(hit) : hit.Landed(Point, tolerance)).Filter(accept), tolerance)
           select face;
}

public sealed record PointRequest : Request<PointPick> {
    public Guide Guide { get; init; } = new();
    public Option<Point3d> Base { get; init; }
    public Option<double> Distance { get; init; }
    public Option<Point3d> Default { get; init; }
    public bool OnMouseUp { get; init; }
    public Seq<Point3d> SnapPoints { get; init; }
    public Seq<Point3d> ConstructionPoints { get; init; }
    public bool RedrawsWholeFrame { get; init; }
    public Option<System.Drawing.Color> DrawColor { get; init; }

    internal Option<Func<FaceHit, bool>> Faces { get; private init; }
    private Seq<Func<PointPick, IO<Unit>>> Followers { get; init; }
    private Seq<Func<GetPointMouseEventArgs, IO<Unit>>> Moves { get; init; }
    private Seq<Func<GetPoint, GetPointMouseEventArgs, IO<Unit>>> Presses { get; init; }
    private Seq<Func<GetPointDrawEventArgs, Option<PointPick>, IO<Unit>>> Draws { get; init; }
    private Seq<Func<DrawEventArgs, Option<PointPick>, IO<Unit>>> Overlays { get; init; }
    private bool DrawsHover { get; init; }
    private Option<Func<RhinoDoc, PointRequest, IO<PointRequest>>> Opening { get; init; }

    public PointRequest OnFaces(Func<FaceHit, bool> accepts) => this with { Faces = Some(accepts) };

    public PointRequest Opened(Func<RhinoDoc, PointRequest, IO<PointRequest>> open)
        => this with { Opening = Opening.Map<Func<RhinoDoc, PointRequest, IO<PointRequest>>>(prior => (doc, held) => prior(doc, held).Bind(ready => open(doc, ready))) || Some(open) };

    // --- [HANDLERS]

    public PointRequest OnMouseMove(Func<PointPick, IO<Unit>> handle) => this with { Followers = Followers.Add(handle) };
    public PointRequest OnMouseMove(Func<GetPointMouseEventArgs, IO<Unit>> handle) => this with { Moves = Moves.Add(handle) };

    public PointRequest OnMouseDown(Func<GetPointMouseEventArgs, IO<Unit>> handle) => this with { Presses = Presses.Add((_, args) => handle(args)) };

    public PointRequest OnMouseDown(Func<GetPointMouseEventArgs, Option<PointSnap>, IO<Unit>> handle)
        => this with { Presses = Presses.Add((getter, args) => PointSnap.Read(getter, args.Point).Bind(snap => handle(args, snap))) };

    public PointRequest OnDynamicDraw(Func<GetPointDrawEventArgs, IO<Unit>> handle) => this with { Draws = Draws.Add((args, _) => handle(args)) };
    public PointRequest OnDynamicDraw(Func<GetPointDrawEventArgs, Option<PointPick>, IO<Unit>> handle) => this with { Draws = Draws.Add(handle), DrawsHover = true };

    public PointRequest OnPostDrawObjects(Func<DrawEventArgs, IO<Unit>> handle) => this with { Overlays = Overlays.Add((args, _) => handle(args)) };
    public PointRequest OnPostDrawObjects(Func<DrawEventArgs, Option<PointPick>, IO<Unit>> handle) => this with { Overlays = Overlays.Add(handle), DrawsHover = true };

    // --- [FORMS]

    public Request<(PointPick Pick, Option<Transform> Moved)> Moving(TransformObjectList objects, Func<RhinoViewport, PointPick, Transform> transform)
        => new MovingRequest(this, objects, transform);

    public Request<(PointPick Pick, Option<Transform> Moved)> Moving(Seq<ObjRef> objects, Func<RhinoViewport, PointPick, Transform> transform, bool feedback = true)
        => Prompt.Opened(_ => Scopes.Acquired(IO.lift(() => new TransformObjectList { DisplayFeedbackEnabled = feedback })).Bind(list => IO.lift(() => objects.Iter(list.Add)).Map(_ => Moving(list, transform))));

    // --- [ASKING]

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<PointPick, IO<T>> answered)
        => Ready(doc, ready => ready.Pointed(doc, prompt, static _ => new GetPoint(), static (getter, release) => IO.lift(() => getter.Get(release)),
            (getter, hovered) => (GetResult.Point, ready.Picked(getter, doc, hovered).Bind(answered))));

    internal IO<T> Ready<T>(RhinoDoc doc, Func<PointRequest, IO<T>> ask)
        => Opening.Match(Some: open => open(doc, this with { Opening = None }).Asking(ready => ready.Ready(doc, ask)), None: () => ask(this));

    internal IO<T> Pointed<TGetter, T>(
        RhinoDoc doc, Prompt<T> prompt, Func<Atom<Option<PointPick>>, TGetter> create, Func<TGetter, bool, IO<GetResult>> get,
        Func<TGetter, Atom<Option<PointPick>>, (GetResult Result, IO<T> Then)> answered, bool needsSamples = false)
        where TGetter : GetPoint
        => atomIO(Option<PointPick>.None).Bind(hovered => prompt.Run(doc, () => create(hovered), (getter, fail) => {
            bool samples = needsSamples || Faces.IsSome || DrawsHover || !Followers.IsEmpty;
            bool release = OnMouseUp || !Presses.IsEmpty;
            IO<PointPick> Pick(GetPointMouseEventArgs args) => Sample(doc, getter, hovered, args, samples);
            IO<Unit> On<TArgs, THandler>(HostEvent<TArgs> source, Seq<THandler> handlers, Func<THandler, TArgs, IO<Unit>> handle)
                => handlers.IterM(handler => source.Within(args => IO.lift(() => handle(handler, args)).Flatten().Catch(fail).As()));

            return from based in IO.lift(() => Base.Iter(point => getter.SetBasePoint(point, showDistanceInStatusBar: true)))
                   from retained in Scopes.Released(IO.lift(() => GC.KeepAlive(Guide)))
                   from guided in Guide.Applied(getter, Base)
                   from set in IO.lift(() => {
                       Distance.Iter(getter.ConstrainDistanceFromBasePoint);
                       Conversions.Present(!SnapPoints.IsEmpty, SnapPoints).Iter(points => getter.AddSnapPoints([.. points]));
                       Conversions.Present(!ConstructionPoints.IsEmpty, ConstructionPoints).Iter(points => getter.AddConstructionPoints([.. points]));
                       Default.Iter(getter.SetDefaultPoint);
                       getter.FullFrameRedrawDuringGet |= RedrawsWholeFrame || !Overlays.IsEmpty;
                       DrawColor.Iter(color => getter.DynamicDrawColor = color);
                   })
                   from moved in On(HostEvent.Of<GetPointMouseEventArgs>(h => getter.MouseMove += h, h => getter.MouseMove -= h),
                       Moves.Add(args => Pick(args).Bind(pick => Followers.IterM(follow => follow(pick)))),
                       (move, args) => getter.InterruptMouseMove() ? unitIO : move(args))
                   from pressed in On(HostEvent.Of<GetPointMouseEventArgs>(h => getter.MouseDown += h, h => getter.MouseDown -= h),
                       release ? Presses.Add((_, args) => Pick(args).Map(unit)) : Presses, (press, args) => press(getter, args))
                   from drawn in On(HostEvent.Of<GetPointDrawEventArgs>(h => getter.DynamicDraw += h, h => getter.DynamicDraw -= h),
                       Draws, (draw, args) => draw(args, hovered.Value))
                   from overlaid in On(HostEvent.Of<DrawEventArgs>(h => getter.PostDrawObjects += h, h => getter.PostDrawObjects -= h),
                       Overlays, (draw, args) => draw(args, hovered.Value))
                   from result in get(getter, release)
                   select result;
        }, getter => [answered(getter, hovered)]));

    internal IO<PointPick> Picked(GetPoint getter, RhinoDoc doc, Atom<Option<PointPick>> hovered)
        => hovered.ValueIO.Bind(last => PointPick.Of(getter, doc, last, Faces, Guide));

    private IO<PointPick> Sample(RhinoDoc doc, GetPoint getter, Atom<Option<PointPick>> hovered, GetPointMouseEventArgs args, bool detailed)
        => from pick in detailed ? PointPick.Passing(doc, getter, args, Faces, Guide) : IO.lift(() => PointPick.Passing(doc, args))
           from held in hovered.SwapIO(_ => Some(pick))
           select pick;
}

internal sealed record WindowPointRequest(PointRequest Point) : Request<(System.Drawing.Point At, Option<ViewFrame> View)> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<(System.Drawing.Point At, Option<ViewFrame> View), IO<T>> answered)
        => Point.Ready(doc, ready => ready.Pointed(doc, prompt, static _ => new GetPoint(), static (getter, release) => IO.lift(() => getter.Get(release, get2DPoint: true)),
            (getter, hovered) => (GetResult.Point2d, hovered.ValueIO.Bind(last => {
                System.Drawing.Point at = getter.Point2d();
                return PointPick.Within(doc, Optional(getter.View()), last, PointPick.Client(at), viewport => IO.pure((at, viewport.Map(ViewFrame.Of)))).Bind(answered);
            }))));
}

internal sealed record MovingRequest(PointRequest Point, TransformObjectList Objects, Func<RhinoViewport, PointPick, Transform> Transform)
    : Request<(PointPick Pick, Option<Transform> Moved)> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<(PointPick Pick, Option<Transform> Moved), IO<T>> answered)
        => Point.Ready(doc, ready => ready.Pointed(doc, prompt,
            hovered => new TransformGetter(doc, ready.Guide, Transform, hovered),
            Got,
            (getter, hovered) => (GetResult.Point, ready.Picked(getter, doc, hovered).Bind(pick => Moved(getter, doc, pick)).Bind(answered)),
            needsSamples: true));

    private IO<GetResult> Got(TransformGetter getter, bool release)
        => IO.lift(() => getter.AddTransformObjects(Objects)).Bind(_ => release
            ? Scopes.Changed(() => getter.ObjectList.DisplayFeedbackEnabled, enabled => getter.ObjectList.DisplayFeedbackEnabled = enabled, value: true)
                .Bind(_ => IO.lift(() => getter.Get(onMouseUp: true))).Bracket()
            : IO.lift(getter.GetXform));

    private IO<(PointPick Pick, Option<Transform> Moved)> Moved(TransformGetter getter, RhinoDoc doc, PointPick pick)
        => pick.View.Match(
            Some: view => Viewports.With(doc, view.Viewport, live => IO.lift(() => Transform(live.Viewport, pick)).Map(static moved => Conversions.Present(moved.IsValid, moved))),
            None: () => IO.lift(() => Conversions.Present(getter.HaveTransform && getter.Transform.IsValid, getter.Transform)))
            .Map(moved => (Pick: pick, Moved: moved));
}

internal sealed class TransformGetter(RhinoDoc document, Guide guide, Func<RhinoViewport, PointPick, Transform> transform, Atom<Option<PointPick>> sampled) : GetTransform {
    public override Transform CalculateTransform(RhinoViewport viewport, Point3d point)
        => transform(viewport, sampled.Value.Filter(pick => pick.View.Exists(view => view.Viewport == viewport.Id) && pick.Resolved == point)
            .IfNone(() => new PointPick(point, Viewports.Units(document, Some(viewport)), ViewFrame.Of(viewport)) {
                Base = PointPick.Started(this), Frame = guide.Frame(this, Some(viewport), point),
            }));
}
