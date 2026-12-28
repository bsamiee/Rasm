using System.ComponentModel;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Input;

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

[Description("Where a person points, on the way there as in the answer, so one function can preview a point and take it. A point typed or taken as the default has no place in a window")]
public sealed record PointPick(Point3d Point, LengthUnit Unit, Option<ViewFrame> View) {
    private const HeldKey Pressed = HeldKey.Shift | HeldKey.Control | HeldKey.LeftButton | HeldKey.RightButton | HeldKey.MiddleButton;

    [Description("Where Rhino has the point, before it moved onto a face")]
    public Point3d Resolved => RawPoint.IfNone(Point);

    internal Option<Point3d> RawPoint { get; init; }
    public Option<Point3d> Base { get; init; }

    [Description("The object under the answer. A point on its way has none")]
    public Option<ObjRef> On { get; init; }

    public Option<FaceHit> Face { get; init; }
    public Option<PointSnap> Snap { get; init; }

    [Description("Plane of what the guide keeps the point on, laid through it")]
    public Option<Plane> Frame { get; init; }

    public Option<System.Drawing.Point> WindowPoint { get; init; }
    public HeldKey Keys { get; init; }

    [Description("A number typed at the prompt and not entered yet")]
    public Option<double> Typed { get; init; }

    public bool GotDefault { get; init; }

    public Option<UnitsNet.Length> FromBase => Base.Map(start => Quantities.From(Point.DistanceTo(start), Unit));

    public Option<Vector3d> Direction => Base.Map(start => Point - start);

    // --- [ON_THE_WAY]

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
               Some: accepts => FaceUnder(doc, args.Viewport, args.WindowPoint, args.Point, snap, guide.Constraint.IsNone && pick.Typed.IsNone, accepts),
               None: static () => IO.pure(Option<FaceHit>.None))
           let landed = pick.Landed(face)
           select landed with { Frame = guide.Frame(getter, Some(args.Viewport), landed.Point) };

    private PointPick Landed(Option<FaceHit> face)
        => face.Match(Some: hit => this with { Point = hit.At, Face = hit, RawPoint = Conversions.Present(hit.At != Point, Point) }, None: () => this);

    // --- [ANSWERS]

    [Description("Uses the viewport the last move was in, a detail included, and otherwise the main one of the view")]
    internal static IO<T> Within<T>(RhinoDoc doc, Option<RhinoView> parent, Option<PointPick> last, Option<System.Drawing.Point> window,
        Func<Option<RhinoViewport>, IO<T>> use)
        => last.Filter(move => window.IsSome && window == move.WindowPoint).Bind(static move => move.View)
            .Filter(frame => parent.IsSome && frame.ParentView == parent.Map(static view => view.RuntimeSerialNumber))
            .Match(Some: frame => Viewports.With(doc, frame.Viewport, live => use(Some(live.Viewport))),
                None: () => use(parent.Filter(static view => view is not RhinoPageView).Map(static view => view.MainViewport)));

    internal static IO<PointPick> Of(
        GetPoint getter, RhinoDoc doc, EnvIO scope, Option<PointPick> last, Option<Func<FaceHit, bool>> faces, Guide guide) {
        return from parent in IO.lift(() => Optional(getter.View()))
               let point = getter.Point()
               let client = getter.GotDefault() || parent.IsNone ? None : Client(getter.Point2d())
               from picked in Within(doc, parent, last, client, viewport => Pick(point, client, getter.GotDefault(), viewport))
               select picked;

        IO<PointPick> Pick(Point3d point, Option<System.Drawing.Point> client, bool gotDefault, Option<RhinoViewport> viewport)
            => from touched in gotDefault ? IO.pure(Option<ObjRef>.None) : Scopes.Acquired(Calls.Maybe(() => getter.PointOnObject())).Scoped(Some(scope))
               from snap in gotDefault ? IO.pure(Option<PointSnap>.None) : PointSnap.Read(getter, point, Some(touched))
               from keys in client.IsSome ? HeldKeys.Read : IO.pure(HeldKey.None)
               from tolerance in Tolerances.Read(doc, Viewports.SpaceIn(viewport)).Map(static held => held.Absolute)
               let view = viewport.Map(ViewFrame.Of)
               let pick = new PointPick(point, Viewports.Units(doc, viewport), view) {
                   Base = Started(getter), On = touched, Snap = snap, WindowPoint = client, Keys = keys, Typed = NumberTyped(getter), GotDefault = gotDefault,
               }
               from face in (from port in viewport from at in client from accepts in faces select (Port: port, At: at, Accepts: accepts)).Match(
                   Some: sample => last.Filter(move => move.WindowPoint == client && point.IsValid && move.Resolved.DistanceToSquared(point) <= tolerance * tolerance
                           && move.View.Map(static frame => frame.Viewport) == view.Map(static frame => frame.Viewport) && move.Snap == snap)
                       .Match(Some: move => IO.pure(move.Face), None: () => FaceUnder(doc, sample.Port, sample.At, point, snap,
                           guide.Constraint.IsNone && pick.Typed.IsNone, sample.Accepts)),
                   None: () => IO.lift(() => touched.Bind(reference => FaceHit.Of(reference, point, tolerance))
                       .Bind(hit => hit.Landed(point, tolerance)).Filter(hit => faces.ForAll(accepts => accepts(hit)))))
               let landed = pick.Landed(face)
               select landed with { Frame = guide.Frame(getter, viewport, landed.Point) };
    }

    [Description("A point typed at a prompt that asks for something else")]
    internal static IO<PointPick> Typing(GetBaseClass getter, RhinoDoc doc)
        => getter is GetPoint point
            ? IO.env.Bind(scope => Of(point, doc, scope, None, None, new Guide()))
            : IO.lift(() => Optional(getter.View()).Map(static view => view.ActiveViewport)).Map(viewport =>
                new PointPick(getter.Point(), Viewports.Units(doc, viewport), viewport.Map(ViewFrame.Of)) {
                    GotDefault = getter.GotDefault(), WindowPoint = getter.GotDefault() ? None : Client(getter.Point2d()),
                });

    internal static Option<Point3d> Started(GetPoint getter) => Conversions.Present(getter.TryGetBasePoint(out Point3d start), start);

    private static Option<double> NumberTyped(GetPoint getter) => getter.NumberPreview(out double number) ? Some(number) : None;

    internal static Option<System.Drawing.Point> Client(System.Drawing.Point window)
        => Conversions.Present(window.X != RhinoMath.UnsetIntIndex && window.Y != RhinoMath.UnsetIntIndex, window);

    // --- [FACES]

    private static IO<Option<FaceHit>> FaceUnder(RhinoDoc doc, RhinoViewport viewport, System.Drawing.Point at, Point3d point,
        Option<PointSnap> snap, bool project, Func<FaceHit, bool> accept)
        => from tolerance in Tolerances.Read(doc, Viewports.SpaceIn(viewport)).Map(static held => held.Absolute)
           from snapped in IO.lift(() => snap.Bind(static held => held.On).Filter(source => source.Document == Some(doc.RuntimeSerialNumber)).Bind(source => {
               using ObjRef reference = new(doc, source.ObjectId, Conversions.Unset(source.Component));
               return FaceHit.Of(reference, point, tolerance).Bind(hit => hit.Landed(point, tolerance)).Filter(accept);
           }))
           let unconstrained = project && snap.IsNone && UnderPointer(viewport, at, point)
           from face in snapped.IsSome ? IO.pure(snapped)
               : Picks.Face(viewport, at, hit => (unconstrained ? Some(hit) : hit.Landed(point, tolerance)).Filter(accept))
           select face;

    private static bool UnderPointer(RhinoViewport viewport, System.Drawing.Point at, Point3d point)
        => Viewports.Project(viewport, point).Exists(sample =>
            sample.Client.DistanceTo(new Point2d(at.X, at.Y)) <= (viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d));
}

[Description("Asks for a point in a view, with what guides it, what is drawn meanwhile and what follows the pointer")]
public sealed record PointRequest : Request<PointPick> {
    public Guide Guide { get; init; } = new();
    public Option<Point3d> Base { get; init; }
    public Option<double> Distance { get; init; }
    public Option<Point3d> Default { get; init; }

    [Description("Takes the point where the button is let go, for a drag, in place of where it is pressed")]
    public bool OnMouseUp { get; init; }

    [Description("Points drawn to while object snaps are on")]
    public Seq<Point3d> SnapPoints { get; init; }

    [Description("Points drawn to even while object snaps are off, such as the joints of a grid of one's own")]
    public Seq<Point3d> ConstructionPoints { get; init; }

    public bool RedrawsWholeFrame { get; init; }
    public Option<System.Drawing.Color> DrawColor { get; init; }

    internal Option<Func<FaceHit, bool>> Faces { get; private init; }
    private Seq<PointHandler> Handlers { get; init; }
    private Option<Func<RhinoDoc, PointRequest, IO<PointRequest>>> Opening { get; init; }

    [Description("Lands on the face under the pointer that is accepted, inside blocks too")]
    public PointRequest OnFaces(Func<FaceHit, bool> accepts) => this with { Faces = Some(accepts) };

    [Description("Completes the request once it is asked, from what the document holds or a resource that ends with the prompt")]
    public PointRequest Opened(Func<RhinoDoc, PointRequest, IO<PointRequest>> open)
        => this with { Opening = Opening.Map<Func<RhinoDoc, PointRequest, IO<PointRequest>>>(prior => (doc, held) => prior(doc, held).Bind(ready => open(doc, ready))) || Some(open) };

    // --- [HANDLERS]

    [Description("Told where the pointer is, with its snap, face and keys")]
    public PointRequest OnMouseMove(Func<PointPick, IO<Unit>> handle) => With(new PointHandler { Follows = Some(handle), Hovers = true });

    public PointRequest OnMouseMove(Func<GetPointMouseEventArgs, IO<Unit>> handle) => With(PointHandler.Moving((_, _, args) => handle(args)));

    public PointRequest OnMouseDown(Func<GetPointMouseEventArgs, IO<Unit>> handle) => With(PointHandler.Pressing((_, _, args) => handle(args)) with { Releases = true });

    public PointRequest OnMouseDown(Func<GetPointMouseEventArgs, Option<PointSnap>, IO<Unit>> handle)
        => With(PointHandler.Pressing((getter, _, args) => PointSnap.Read(getter, args.Point).Bind(snap => handle(args, snap))) with { Releases = true });

    public PointRequest OnDynamicDraw(Func<GetPointDrawEventArgs, IO<Unit>> handle) => With(PointHandler.Drawing((_, args) => handle(args)));

    public PointRequest OnDynamicDraw(Func<GetPointDrawEventArgs, Option<PointPick>, IO<Unit>> handle)
        => With(PointHandler.Drawing((hovered, args) => hovered.ValueIO.Bind(last => handle(args, last))) with { Hovers = true });

    [Description("Draws among the objects of the model in place of over them")]
    public PointRequest OnPostDrawObjects(Func<DrawEventArgs, IO<Unit>> handle) => With(PointHandler.PostDrawing((_, args) => handle(args)));

    public PointRequest OnPostDrawObjects(Func<DrawEventArgs, Option<PointPick>, IO<Unit>> handle)
        => With(PointHandler.PostDrawing((hovered, args) => hovered.ValueIO.Bind(last => handle(args, last))) with { Hovers = true });

    private PointRequest With(PointHandler handler) => this with { Handlers = Handlers.Add(handler) };

    // --- [FORMS]

    [Description("The same request for a place in a window, whether or not a point of the model lies there")]
    public Request<(System.Drawing.Point At, Option<ViewFrame> View)> InWindow => new WindowPointRequest(this);

    [Description("The same request while these objects follow the pointer by a transform, which the answer states beside the point")]
    public Request<(PointPick Pick, Option<Transform> Moved)> Moving(TransformObjectList objects, Func<RhinoViewport, PointPick, Transform> transform)
        => new MovingRequest(this, objects, transform);

    public Request<(PointPick Pick, Option<Transform> Moved)> Moving(Seq<ObjRef> objects, Func<RhinoViewport, PointPick, Transform> transform, bool feedback = true)
        => Prompt.Opened(_ => Scopes.Acquired(IO.lift(() => new TransformObjectList { DisplayFeedbackEnabled = feedback })).Bind(list => IO.lift(() => objects.Iter(list.Add)).Map(_ => Moving(list, transform))));

    // --- [ASKING]

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<PointPick, IO<T>> answered)
        => IO.env.Bind(scope => Ready(doc, ready => ready.Pointed(doc, prompt, static _ => new GetPoint(), static (getter, release) => IO.lift(() => getter.Get(release)),
            (getter, hovered) => (GetResult.Point, ready.Picked(getter, doc, hovered, scope).Bind(answered)))));

    internal IO<T> Ready<T>(RhinoDoc doc, Func<PointRequest, IO<T>> ask)
        => Opening.Match(Some: open => open(doc, this with { Opening = None }).Bind(ready => ready.Ready(doc, ask)).Bracket(), None: () => ask(this));

    internal IO<T> Pointed<TGetter, T>(
        RhinoDoc doc, Prompt<T> prompt, Func<Atom<Option<PointPick>>, TGetter> create, Func<TGetter, bool, IO<GetResult>> get,
        Func<TGetter, Atom<Option<PointPick>>, (GetResult Result, IO<T> Then)> answered, bool needsSamples = false)
        where TGetter : GetPoint
        => atomIO(Option<PointPick>.None).Bind(hovered => prompt.Run(doc, () => create(hovered), (getter, fail) => {
            bool samples = needsSamples || Faces.IsSome || Handlers.Exists(static handler => handler.Hovers);
            bool release = OnMouseUp || Handlers.Exists(static handler => handler.Releases);
            Seq<Func<PointPick, IO<Unit>>> follows = Handlers.Choose(static handler => handler.Follows).Strict();
            PointHandler hovering = PointHandler.Moving((active, _, args) => Sample(doc, active, hovered, args, samples).Bind(pick => follows.IterM(follow => follow(pick))));
            Option<PointHandler> pressing = Conversions.Present(release, PointHandler.Pressing((active, _, args) => Sample(doc, active, hovered, args, samples).Map(unit)));
            return from based in IO.lift(() => Base.Iter(point => getter.SetBasePoint(point, showDistanceInStatusBar: true)))
                   from retained in Scopes.Released(IO.lift(() => GC.KeepAlive(Guide)))
                   from guided in Guide.Applied(getter, Base)
                   from set in IO.lift(() => {
                       Distance.Iter(getter.ConstrainDistanceFromBasePoint);
                       Conversions.Present(!SnapPoints.IsEmpty, SnapPoints).Iter(points => getter.AddSnapPoints([.. points]));
                       Conversions.Present(!ConstructionPoints.IsEmpty, ConstructionPoints).Iter(points => getter.AddConstructionPoints([.. points]));
                       Default.Iter(getter.SetDefaultPoint);
                       getter.FullFrameRedrawDuringGet |= RedrawsWholeFrame || Handlers.Exists(static handler => handler.Redraws);
                       DrawColor.Iter(color => getter.DynamicDrawColor = color);
                   })
                   from attached in (Handlers.Add(hovering) + pressing.ToSeq()).Choose(static handler => handler.Attach).IterM(attach => attach(getter, hovered, fail))
                   from result in get(getter, release)
                   select result;
        }, getter => [answered(getter, hovered)]));

    internal IO<PointPick> Picked(GetPoint getter, RhinoDoc doc, Atom<Option<PointPick>> hovered, EnvIO scope)
        => hovered.ValueIO.Bind(last => PointPick.Of(getter, doc, scope, last, Faces, Guide));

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
                return PointPick.Within(doc, Optional(getter.View()), last, PointPick.Client(at), viewport => answered((at, viewport.Map(ViewFrame.Of))));
            }))));
}

internal sealed record MovingRequest(PointRequest Point, TransformObjectList Objects, Func<RhinoViewport, PointPick, Transform> Transform)
    : Request<(PointPick Pick, Option<Transform> Moved)> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<(PointPick Pick, Option<Transform> Moved), IO<T>> answered)
        => IO.env.Bind(scope => Point.Ready(doc, ready => ready.Pointed(doc, prompt,
            hovered => new TransformGetter(doc, ready.Guide, Transform, hovered),
            Got,
            (getter, hovered) => (GetResult.Point, ready.Picked(getter, doc, hovered, scope).Bind(pick => Moved(getter, doc, pick)).Bind(answered)),
            needsSamples: true)));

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

[Description("What one listener of a prompt needs, and how it is attached")]
internal sealed record PointHandler {
    internal Option<Func<GetPoint, Atom<Option<PointPick>>, Func<Error, IO<Unit>>, IO<Unit>>> Attach { get; private init; }
    internal Option<Func<PointPick, IO<Unit>>> Follows { get; init; }
    internal bool Hovers { get; init; }
    internal bool Releases { get; init; }
    internal bool Redraws { get; private init; }

    internal static PointHandler Moving(Func<GetPoint, Atom<Option<PointPick>>, GetPointMouseEventArgs, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<GetPointMouseEventArgs>(handler => getter.MouseMove += handler, handler => getter.MouseMove -= handler),
            (getter, hovered, args) => IO.lift(getter.InterruptMouseMove).Bind(interrupted => unless(interrupted, handle(getter, hovered, args)).As()));

    internal static PointHandler Pressing(Func<GetPoint, Atom<Option<PointPick>>, GetPointMouseEventArgs, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<GetPointMouseEventArgs>(handler => getter.MouseDown += handler, handler => getter.MouseDown -= handler), handle);

    internal static PointHandler Drawing(Func<Atom<Option<PointPick>>, GetPointDrawEventArgs, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<GetPointDrawEventArgs>(handler => getter.DynamicDraw += handler, handler => getter.DynamicDraw -= handler),
            (_, hovered, args) => handle(hovered, args));

    internal static PointHandler PostDrawing(Func<Atom<Option<PointPick>>, DrawEventArgs, IO<Unit>> handle)
        => On(static getter => HostEvent.Of<DrawEventArgs>(handler => getter.PostDrawObjects += handler, handler => getter.PostDrawObjects -= handler),
            (_, hovered, args) => handle(hovered, args)) with { Redraws = true };

    private static PointHandler On<TArgs>(Func<GetPoint, HostEvent<TArgs>> source, Func<GetPoint, Atom<Option<PointPick>>, TArgs, IO<Unit>> handle)
        => new() {
            Attach = Some<Func<GetPoint, Atom<Option<PointPick>>, Func<Error, IO<Unit>>, IO<Unit>>>(
                (getter, hovered, fail) => source(getter).Within(args => IO.lift(() => handle(getter, hovered, args)).Flatten().Catch(fail).As())),
        };
}
