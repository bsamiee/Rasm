using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.Viewport;
using Rasm.Rhino.Widgets;
using Rasm.Telemetry;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Collections;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.Runtime;

namespace Rasm.Rhino.Commands;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ViewFrame(ViewportTarget Viewport, Plane ConstructionPlane);

public sealed record PointPick(Point3d Point, LengthUnit Unit, Option<ViewFrame> View);

public sealed record WorldPick(PointPick Pick, bool GotDefault, OsnapModes Osnap, Option<Point3d> Base, Option<ObjRef> On) {
    public Option<Length> FromBase => Base.Map(start => Quantities.From(Pick.Point.DistanceTo(start), Pick.Unit));
}

public sealed record WindowPick(System.Drawing.Point Point, Option<ViewFrame> View);

public sealed record TransformPick(WorldPick Pick, Option<Transform> Xform);

public sealed record Entered<TValue>(TValue Value, bool GotDefault);

[RegularUnion]
public abstract partial record SelectionEnd {
    public sealed record OnEnter : SelectionEnd;
    public sealed record AtMinimum : SelectionEnd;
    public sealed record AtCount(int Maximum) : SelectionEnd;
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record NumberEntry<T> {
    private NumberEntry(bool zero) => Zero = zero;
    public bool Zero { get; }
    public sealed record Plain(bool Zero, Func<double, IO<T>> Then) : NumberEntry<T>(Zero);
    public sealed record Distance(bool Zero, Func<Length, IO<T>> Then) : NumberEntry<T>(Zero);
}

public sealed record NothingEntry<T>(Option<string> Shown, IO<T> Then);

public sealed record ColorEntry<T>(Option<Color> Default, Func<Color, IO<T>> Then);

public sealed record TimeoutEntry<T>(Duration Wait, IO<T> Then);

public sealed record Accepts<T> {
    public Option<NothingEntry<T>> Nothing { get; init; }
    public Option<IO<T>> Undo { get; init; }
    public Option<Func<string, IO<T>>> String { get; init; }
    public Option<ColorEntry<T>> Color { get; init; }
    public Option<NumberEntry<T>> Number { get; init; }
    public Option<Func<PointPick, IO<T>>> Point { get; init; }
    public Option<TimeoutEntry<T>> Timeout { get; init; }
    public Option<Func<object, IO<T>>> Message { get; init; }
    public Option<Func<Error, IO<T>>> Refused { get; init; }
}

public sealed record Route<T>(GetResult Result, IO<T> Then) {
    public IO<Unit> Enable { get; init; } = IO.pure(unit);
}

public sealed record PointHandler(Func<GetPoint, IO<Unit>> Attach, bool Released, bool FullFrame) {
    public static PointHandler MouseMove(Func<GetPointMouseEventArgs, IO<Unit>> handle) =>
        On(static (getter, handler) => getter.MouseMove += handler, static (getter, handler) => getter.MouseMove -= handler, handle, released: false, fullFrame: false);

    public static PointHandler MouseDown(Func<GetPointMouseEventArgs, IO<Unit>> handle) =>
        On(static (getter, handler) => getter.MouseDown += handler, static (getter, handler) => getter.MouseDown -= handler, handle, released: true, fullFrame: false);

    public static PointHandler DynamicDraw(Func<GetPointDrawEventArgs, IO<Unit>> handle) =>
        On(static (getter, handler) => getter.DynamicDraw += handler, static (getter, handler) => getter.DynamicDraw -= handler, handle, released: false, fullFrame: false);

    public static PointHandler PostDraw(Func<DrawEventArgs, IO<Unit>> handle) =>
        On(static (getter, handler) => getter.PostDrawObjects += handler, static (getter, handler) => getter.PostDrawObjects -= handler, handle, released: false, fullFrame: true);

    private static PointHandler On<TArgs>(
        Action<GetPoint, EventHandler<TArgs>> add, Action<GetPoint, EventHandler<TArgs>> remove, Func<TArgs, IO<Unit>> handle, bool released, bool fullFrame,
        [CallerArgumentExpression(nameof(add))] string label = "") =>
        new(getter => Subscriptions.Inline<TArgs>(handler => add(getter, handler), handler => remove(getter, handler), label)
            .Attach(args => handle(args).Catch(static error => IO.lift(() => GetBaseClass.PostCustomMessage(error))).As()), released, fullFrame);
}

public record GetterRequest<TGetter, T>(string Prompt) where TGetter : GetBaseClass {
    public Accepts<T> Accept { get; init; } = new();
    public Seq<OptionSpec<T>> Options { get; init; }
    public Seq<Func<TGetter, IO<Unit>>> Configure { get; init; }
}

public sealed record PointRequest<T>(string Prompt) : GetterRequest<GetPoint, T>(Prompt) {
    public Option<Point3d> Default { get; init; }
    public bool OnMouseUp { get; init; }
    public Seq<PointHandler> Handlers { get; init; }
    internal bool Released => OnMouseUp || Handlers.Exists(static handler => handler.Released);
}

public sealed record EntryRequest<TGetter, TValue, T>(string Prompt) : GetterRequest<TGetter, T>(Prompt) where TGetter : GetBaseClass {
    public Option<TValue> Default { get; init; }
}

public sealed record ObjectRequest<T>(string Prompt) : GetterRequest<GetObject, T>(Prompt) {
    public Option<int> Minimum { get; init; } = 1;
    public SelectionEnd End { get; init; } = new SelectionEnd.AtCount(1);
}

public sealed record EdgeSlide(bool Across, bool Absolute, double Smoothness, double Amount);

public sealed record EdgeSlideRequest<TGeometry, T>(string Prompt, TGeometry Geometry, Seq<ComponentIndex> Components) : GetterRequest<GetPoint, T>(Prompt) where TGeometry : GeometryBase {
    public EdgeSlide Slide { get; init; } = new(Across: true, Absolute: false, Smoothness: 0d, Amount: 0d);
}

public sealed record StageTransitions<TStage, TValue>(
    Func<TStage, IO<StageStep<TStage, TValue>>> Advance,
    Func<TStage, IO<StageStep<TStage, TValue>>> Replace,
    Func<Error, IO<StageStep<TStage, TValue>>> Retry,
    Func<TValue, IO<StageStep<TStage, TValue>>> Done,
    Accepts<StageStep<TStage, TValue>> Accept);

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record StageStep<TStage, TValue> {
    internal static IO<Next<(TStage Current, Seq<TStage> Earlier), TValue>> Transition(
        (TStage Current, Seq<TStage> Earlier) trail, Func<TStage, StageTransitions<TStage, TValue>, IO<StageStep<TStage, TValue>>> prompt) =>
        prompt(trail.Current, Transitions(trail)).Bind(step => step.Switch(
            trail,
            advance: static (at, advance) => IO.pure(Next.Loop<(TStage Current, Seq<TStage> Earlier), TValue>((advance.Stage, advance.Undoable ? at.Current.Cons(at.Earlier) : at.Earlier))),
            back: static (_, back) => IO.pure(Next.Loop<(TStage Current, Seq<TStage> Earlier), TValue>((back.Stage, back.Earlier))),
            retry: static (at, retry) => IO.lift(() => RhinoApp.WriteLine(retry.Rejection.Messages())).Map(_ => Next.Loop<(TStage Current, Seq<TStage> Earlier), TValue>(at)),
            done: static (_, done) => IO.pure(Next.Done<(TStage Current, Seq<TStage> Earlier), TValue>(done.Value))));

    private static readonly Func<Error, IO<StageStep<TStage, TValue>>> s_retried = static error => IO.pure<StageStep<TStage, TValue>>(new Retry(error));

    private static StageTransitions<TStage, TValue> Transitions((TStage Current, Seq<TStage> Earlier) trail) =>
        new(
            static stage => IO.pure<StageStep<TStage, TValue>>(new Advance(stage, Undoable: true)),
            static stage => IO.pure<StageStep<TStage, TValue>>(new Advance(stage, Undoable: false)),
            s_retried,
            static value => IO.pure<StageStep<TStage, TValue>>(new Done(value)),
            new Accepts<StageStep<TStage, TValue>> {
                Undo = trail.Earlier.Head.Map(earlier => IO.pure<StageStep<TStage, TValue>>(new Back(earlier, trail.Earlier.Tail))),
                Refused = Some(s_retried),
            });

    public sealed record Advance(TStage Stage, bool Undoable) : StageStep<TStage, TValue>;

    public sealed record Back : StageStep<TStage, TValue> {
        internal Back(TStage stage, Seq<TStage> earlier) => (Stage, Earlier) = (stage, earlier);

        public TStage Stage { get; }

        public Seq<TStage> Earlier { get; }
    }

    public sealed record Retry(Error Rejection) : StageStep<TStage, TValue>;

    public sealed record Done(TValue Value) : StageStep<TStage, TValue>;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CallbackGetTransform(RhinoDoc document, Func<RhinoViewport, PointPick, Transform> calculate) : GetTransform {
    public override Transform CalculateTransform(RhinoViewport viewport, Point3d point) =>
        calculate(viewport, new PointPick(point, Viewports.Units(document, Some(viewport)), Some(Getters.Located(viewport))));
}

[SupportedOSPlatform("macos27.0")]
internal sealed unsafe class EdgeSlider : IDisposable {
    private EdgeSlider(nint created) => _slider = created;

    private nint _slider;

    public static IO<EdgeSlider> Of(GeometryBase geometry, Seq<ComponentIndex> components, double minimumEdgeLength) =>
        from sorted in IO.lift(
            from held in geometry.Within(components)
            from rows in Products.Each(held, (component, at) => (component.ComponentIndexType, geometry) switch {
                (ComponentIndexType.MeshTopologyEdge or ComponentIndexType.SubdEdge, _) => Fin.Succ((Edge: Some(component.Index), Vertex: Option<int>.None)),
                (ComponentIndexType.MeshTopologyVertex or ComponentIndexType.SubdVertex, _) => (Edge: Option<int>.None, Vertex: Some(component.Index)),
                (ComponentIndexType.MeshVertex, Mesh mesh) => (Edge: Option<int>.None, Vertex: Some(mesh.TopologyVertices.TopologyVertexIndex(component.Index))),
                (var kind, _) => Fault.Of(RhinoReason.Mismatched, kind, at),
            })
            select (Edges: rows.Map(static row => row.Edge).Somes(), Vertices: rows.Map(static row => row.Vertex).Somes()))
        from created in Native.Call<nint>(geometry.ObjectType, (_, made) => {
            fixed (int* edges = sorted.Edges.AsSpan(), vertices = sorted.Vertices.AsSpan()) {
                rasm_rhino_status status = NativeMethods.rasm_rhino_modeling_edge_slider_create(
                    (void*)Interop.NativeGeometryConstPointer(geometry), edges, (nuint)sorted.Edges.Count, vertices, (nuint)sorted.Vertices.Count, minimumEdgeLength, (rasm_rhino_edge_slider**)made);
                GC.KeepAlive(geometry);
                return status;
            }
        })
        select new EdgeSlider(created);

    public void Dispose() => NativeMethods.rasm_rhino_modeling_edge_slider_destroy((rasm_rhino_edge_slider*)Interlocked.Exchange(ref _slider, 0));

    public IO<Option<(Point3d At, EdgeSlide Slide)>> Pick(EdgeSlide slide, Point3d point) =>
        Native.Find<rasm_rhino_edge_slider_pick>(point, (_, pick) => NativeMethods.rasm_rhino_modeling_edge_slider_pick_read((rasm_rhino_edge_slider*)_slider, point, Convert.ToByte(slide.Across), Convert.ToByte(slide.Absolute), pick))
            .Map(found => found.Map(pick => (At: pick.point, Slide: slide with { Amount = pick.amount })));

    public IO<TGeometry> Slide<TGeometry>(EdgeSlide slide) where TGeometry : GeometryBase =>
        Native.Made<TGeometry>(slide, (_, made) => NativeMethods.rasm_rhino_modeling_edge_slider_slide((rasm_rhino_edge_slider*)_slider, Convert.ToByte(slide.Across), Convert.ToByte(slide.Absolute), slide.Amount, slide.Smoothness, (void**)made));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Getters {

    // --- [ROUTES]

    private static IO<T> Run<TBase, TGetter, T>(Func<TGetter> create, GetterRequest<TBase, T> request, RhinoDoc doc, Func<TGetter, IO<GetResult>> get, Func<TGetter, Seq<Route<T>>> own)
        where TBase : GetBaseClass
        where TGetter : TBase =>
        (from getter in use(create)
         from prompted in IO.lift(() => getter.SetCommandPrompt(LocalText.Of(request.Prompt).Local))
         let accepted = Accepted(getter, request, doc)
         from enabled in accepted.TraverseM(static route => route.Enable).As()
         from configured in request.Configure.TraverseM(configure => configure(getter)).As()
         from result in CommandOptions.Using(getter, request.Options, chosen => Routed(own(getter) + accepted + Seq(new Route<T>(GetResult.Option, chosen)), get(getter), request.Prompt, request.Accept.Refused))
         select result).Bracket();

    private static IO<T> Routed<T>(Seq<Route<T>> routes, IO<GetResult> get, string prompt, Option<Func<Error, IO<T>>> refused) =>
        from result in get
        from answer in routes.Find(route => route.Result == result).Match(
            Some: route => result is GetResult.CustomMessage or GetResult.Timeout ? route.Then : refused.Map(refusal => route.Then | @catch(Refuses, refusal)).IfNone(route.Then),
            None: () => IO.fail<T>(result switch {
                GetResult.Cancel or GetResult.Timeout => Errors.Cancelled,
                GetResult.Nothing => Fault.Of(RhinoReason.Nothing, prompt),
                GetResult.ExitRhino => Fault.Of(RhinoReason.Exited, prompt),
                _ => Fault.Of(RhinoReason.Declined, (prompt, result)),
            }))
        select answer;

    private static bool Refuses(Error error) =>
        error.IsExpected && !error.IsCancellation && !Results.Ends(error);

    private static Seq<Route<T>> Accepted<TBase, T>(GetBaseClass getter, GetterRequest<TBase, T> request, RhinoDoc doc) where TBase : GetBaseClass =>
        Seq(
            request.Accept.Nothing.Map(nothing => new Route<T>(GetResult.Nothing, nothing.Then) {
                Enable = IO.lift(() => {
                    getter.AcceptNothing(enable: true);
                    nothing.Shown.Iter(shown => getter.SetCommandPromptDefault(LocalText.Of(shown).Local));
                }),
            }),
            request.Accept.Undo.Map(then => new Route<T>(GetResult.Undo, then) { Enable = IO.lift(() => getter.AcceptUndo(enable: true)) }),
            request.Accept.String.Map(then => new Route<T>(GetResult.String, IO.lift(getter.StringResult).Bind(then)) { Enable = IO.lift(() => getter.AcceptString(enable: true)) }),
            request.Accept.Color.Map(color => new Route<T>(GetResult.Color, IO.lift(getter.Color).Bind(color.Then)) {
                Enable = IO.lift(() => {
                    getter.AcceptColor(enable: true);
                    color.Default.Iter(getter.SetDefaultColor);
                }),
            }),
            request.Accept.Number.Map(number => new Route<T>(GetResult.Number, Numbered(getter, number, doc)) { Enable = IO.lift(() => getter.AcceptNumber(enable: true, number.Zero)) }),
            request.Accept.Point.Map(then => new Route<T>(GetResult.Point, Pick(getter, doc).Bind(then)) { Enable = IO.lift(() => getter.AcceptPoint(enable: true)) }),
            request.Accept.Timeout.Map(timeout => new Route<T>(GetResult.Timeout, timeout.Then) {
                Enable = IO.lift(Conversions.Whole(timeout.Wait, Duration.FromMilliseconds(1))).Bind(milliseconds => IO.lift(() => getter.SetWaitDuration(milliseconds))),
            }),
            request.Accept.Message.Map(message => new Route<T>(GetResult.CustomMessage, Posted(getter, message)) { Enable = IO.lift(() => getter.AcceptCustomMessage(enable: true)) }))
            .Somes();

    private static IO<T> Numbered<T>(GetBaseClass getter, NumberEntry<T> number, RhinoDoc doc) =>
        number.Switch(
            (Getter: getter, Doc: doc),
            plain: static (at, plain) => IO.lift(at.Getter.Number).Bind(plain.Then),
            distance: static (at, distance) => IO.lift(() => Quantities.From(at.Getter.Number(), Viewports.Units(at.Doc, Optional(at.Getter.View()).Map(static view => view.ActiveViewport)))).Bind(distance.Then));

    private static IO<T> Posted<T>(GetBaseClass getter, Func<object, IO<T>> message) =>
        from value in Products.Of(() => getter.CustomMessage())
        from answer in value is Error error ? IO.fail<T>(error) : message(value)
        select answer;

    // --- [POINTS]

    public static IO<T> Point<T>(RhinoDoc doc, PointRequest<T> request, Func<WorldPick, IO<T>> picked) =>
        Pointed(static () => new GetPoint(), doc, request, getter => getter.Get(request.Released), getter => new Route<T>(GetResult.Point, World(getter, doc, picked)));

    public static IO<T> WindowPoint<T>(RhinoDoc doc, PointRequest<T> request, Func<WindowPick, IO<T>> picked) =>
        Pointed(
            static () => new GetPoint(),
            doc,
            request,
            getter => getter.Get(request.Released, get2DPoint: true),
            getter => new Route<T>(GetResult.Point2d, IO.lift(() => new WindowPick(getter.Point2d(), Optional(getter.View()).Map(static view => Located(view.ActiveViewport)))).Bind(picked)));

    public static IO<T> Transformed<T>(
        RhinoDoc doc, PointRequest<T> request, TransformObjectList objects, Func<RhinoViewport, PointPick, Transform> calculate, Func<TransformPick, IO<T>> picked) =>
        Pointed(
            () => new CallbackGetTransform(doc, calculate),
            doc,
            request,
            getter => {
                getter.AddTransformObjects(objects);
                return getter.GetXform();
            },
            getter => new Route<T>(GetResult.Point, World(getter, doc, pick => picked(new TransformPick(pick, Conversions.Present(getter.HaveTransform, getter.Transform))))));

    private static IO<T> Pointed<TGetter, T>(Func<TGetter> create, RhinoDoc doc, PointRequest<T> request, Func<TGetter, GetResult> get, Func<TGetter, Route<T>> answered)
        where TGetter : GetPoint =>
        Run(
            create,
            request.Handlers.IsEmpty ? request : request with { Accept = request.Accept with { Message = request.Accept.Message | Some<Func<object, IO<T>>>(static value => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, value.GetType()))) } },
            doc,
            getter =>
                from handlers in request.Handlers.TraverseM(handler => handler.Attach(getter)).As()
                from result in IO.lift(() => {
                    getter.FullFrameRedrawDuringGet |= request.Handlers.Exists(static handler => handler.FullFrame);
                    request.Default.Iter(getter.SetDefaultPoint);
                    return get(getter);
                })
                select result,
            getter => Seq(answered(getter)));

    private static IO<T> World<T>(GetPoint getter, RhinoDoc doc, Func<WorldPick, IO<T>> picked) =>
        from reference in Products.Maybe(() => getter.PointOnObject()).Bind(static found => found.Traverse(static held => use(IO.pure(held))).As())
        from pick in Pick(getter, doc)
        from value in picked(new WorldPick(pick, getter.GotDefault(), getter.OsnapEventType, Conversions.Present(getter.TryGetBasePoint(out Point3d start), start), reference))
        select value;

    private static IO<PointPick> Pick(GetBaseClass getter, RhinoDoc doc) =>
        IO.lift(() => Optional(getter.View()).Map(static view => view.ActiveViewport)).Map(viewport => new PointPick(getter.Point(), Viewports.Units(doc, viewport), viewport.Map(Located)));

    internal static ViewFrame Located(RhinoViewport viewport) => new(new ViewportTarget.Id(viewport.Id), viewport.ConstructionPlane());

    // --- [OBJECTS]

    public static IO<T> Objects<T>(RhinoDoc doc, ObjectRequest<T> request, Func<Seq<ObjRef>, IO<T>> selected) =>
        Run(
            static () => new GetObject(),
            request,
            doc,
            getter => Selected(getter, request),
            getter => Seq(new Route<T>(GetResult.Object, Products.Many(() => getter.Objects()).Bind(static rows => rows.TraverseM(static row => use(IO.pure(row))).As()).Bind(selected))));

    private static IO<GetResult> Selected<T>(GetObject getter, ObjectRequest<T> request) =>
        IO.lift(() => {
            getter.AcceptEnterWhenDone(request.End.Map(onEnter: true, atMinimum: false, atCount: false));
            return getter.GetMultiple(
                request.Minimum.IfNone(0),
                request.End.Switch(onEnter: static _ => 0, atMinimum: static _ => -1, atCount: static count => count.Maximum));
        });

    // --- [ENTRIES]

    public static IO<T> Number<T>(RhinoDoc doc, EntryRequest<GetNumber, double, T> request, Func<Entered<double>, IO<T>> entered) =>
        Entry(static () => new GetNumber(), doc, request, static (getter, value) => getter.SetDefaultNumber(value), static getter => getter.Get(), GetResult.Number, static getter => getter.Number(), entered);

    public static IO<T> Integer<T>(RhinoDoc doc, EntryRequest<GetInteger, int, T> request, Func<Entered<int>, IO<T>> entered) =>
        Entry(static () => new GetInteger(), doc, request, static (getter, value) => getter.SetDefaultInteger(value), static getter => getter.Get(), GetResult.Number, static getter => getter.Number(), entered);

    public static IO<T> Distance<T>(RhinoDoc doc, EntryRequest<GetNumber, Length, T> request, Func<Entered<Length>, IO<T>> entered) =>
        IO.lift(() => Viewports.Units(doc, Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport))).Bind(space => Entry(
            static () => new GetNumber(), doc, request, (getter, value) => getter.SetDefaultNumber(Quantities.As(value, space)), static getter => getter.Get(), GetResult.Number,
            getter => Quantities.From(getter.Number(), space), entered));

    public static IO<T> Text<T>(RhinoDoc doc, EntryRequest<GetString, string, T> request, bool literal, Func<Entered<string>, IO<T>> entered) =>
        Entry(static () => new GetString(), doc, request, static (getter, value) => getter.SetDefaultString(value), getter => literal ? getter.GetLiteralString() : getter.Get(), GetResult.String,
            static getter => getter.StringResult(), entered);

    public static IO<T> Choice<T>(RhinoDoc doc, GetterRequest<GetOption, T> request) =>
        Run(static () => new GetOption(), request, doc, static getter => IO.lift(getter.Get), static _ => Seq<Route<T>>());

    private static IO<T> Entry<TGetter, TValue, T>(
        Func<TGetter> create, RhinoDoc doc, EntryRequest<TGetter, TValue, T> request, Action<TGetter, TValue> seed, Func<TGetter, GetResult> get, GetResult answered,
        Func<TGetter, TValue> read, Func<Entered<TValue>, IO<T>> entered) where TGetter : GetBaseClass =>
        Run(
            create,
            request,
            doc,
            getter => IO.lift(() => {
                request.Default.Iter(value => seed(getter, value));
                return get(getter);
            }),
            getter => Seq(new Route<T>(answered, IO.lift(() => new Entered<TValue>(read(getter), getter.GotDefault())).Bind(entered))));

    // --- [DRAGS]

    public static IO<T> DragList<T>(Seq<ObjRef> references, bool feedback, Func<TransformObjectList, IO<T>> body) =>
        Listed(list => IO.lift(() => references.Iter(list.Add)), feedback, body);

    public static IO<T> DragList<T>(RhinoDoc doc, ObjectRequest<T> request, bool allowGrips, bool feedback, Func<TransformObjectList, IO<T>> body) =>
        Run(
            static () => new GetObject(),
            request,
            doc,
            getter => Selected(getter, request),
            getter => Seq(new Route<T>(GetResult.Object, Listed(list => Products.Accepted(() => list.AddObjects(getter, allowGrips) > 0), feedback, body))));

    private static IO<T> Listed<T>(Func<TransformObjectList, IO<Unit>> fill, bool feedback, Func<TransformObjectList, IO<T>> body) =>
        (from list in use(() => new TransformObjectList { DisplayFeedbackEnabled = feedback })
         from filled in fill(list)
         from value in body(list)
         select value).Bracket();

    // --- [SLIDES]

    [SupportedOSPlatform("macos27.0")]
    public static IO<T> Slide<TGeometry, T>(RhinoDoc doc, EdgeSlideRequest<TGeometry, T> request, Func<TGeometry, EdgeSlide, IO<T>> slid) where TGeometry : GeometryBase =>
        (from tolerances in Tolerances.Read(doc, Space.Model)
         from slider in Products.Acquired(EdgeSlider.Of(request.Geometry, request.Components, tolerances.Absolute))
         from scope in IO.env
         from preview in IO.lift(static () => Ref(Option<Owned<(Point3d At, TGeometry Geometry)>>.None))
         from color in RhinoTheme.InViewport(WidgetStyleSheet.Feedback)
         from value in Sliding(doc, request, slider, preview, color, scope, slid)
         select value).Bracket();

    [SupportedOSPlatform("macos27.0")]
    private static IO<T> Sliding<TGeometry, T>(
        RhinoDoc doc, EdgeSlideRequest<TGeometry, T> request, EdgeSlider slider, Ref<Option<Owned<(Point3d At, TGeometry Geometry)>>> preview, Color color, EnvIO scope, Func<TGeometry, EdgeSlide, IO<T>> slid)
        where TGeometry : GeometryBase =>
        Products.Clear(preview) >> Point(
            doc,
            new PointRequest<T>(request.Prompt) {
                Accept = request.Accept with {
                    Nothing = request.Accept.Nothing | Some(new NothingEntry<T>(Some(string.Create(LocalText.Culture, $"{request.Slide.Amount}")), Committed(slider, request.Slide, slid))),
                    Number = request.Accept.Number | Some<NumberEntry<T>>(new NumberEntry<T>.Plain(Zero: true, amount => Committed(slider, request.Slide with { Amount = amount }, slid))),
                },
                Options = request.Options + Seq(
                    OptionSpecs.Of("Direction", OptionType.Toggle(new LabelPair("Along", "Across")), request.Slide.Across,
                        across => Sliding(doc, request with { Slide = request.Slide with { Across = across } }, slider, preview, color, scope, slid)),
                    OptionSpecs.Of("OffsetMode", OptionType.Toggle(new LabelPair("Proportional", "Absolute")), request.Slide.Absolute,
                        absolute => Sliding(doc, request with { Slide = request.Slide with { Absolute = absolute } }, slider, preview, color, scope, slid)),
                    OptionSpecs.Of(nameof(EdgeSlide.Smoothness), OptionType.Number(Some(0d), Some(1d)), request.Slide.Smoothness,
                        smoothness => Sliding(doc, request with { Slide = request.Slide with { Smoothness = smoothness } }, slider, preview, color, scope, slid))),
                Configure = request.Configure.Add(getter => request.Geometry switch {
                    Mesh mesh => Products.Accepted(() => getter.Constrain(mesh, allowPickingPointOffObject: true)),
                    SubD subd => Products.Acquired(Products.Of(() => Mesh.CreateFromSubD(subd))).Bind(limit => Products.Accepted(() => getter.Constrain(limit, allowPickingPointOffObject: true))),
                    var other => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, other.ObjectType)),
                }),
                Handlers = [
                    PointHandler.MouseMove(args =>
                        ((from picked in Conversions.Present(args.Point).Traverse(point => slider.Pick(request.Slide, point)).As()
                          from shown in picked.Flatten().Match(
                              Some: held => Products.Replace(preview, Products.Acquired(slider.Slide<TGeometry>(held.Slide)).Map(geometry => (held.At, Geometry: geometry))).Map(unit),
                              None: () => Products.Clear(preview))
                          select shown)
                         | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason == RhinoReason.Declined, _ => Products.Clear(preview)))
                        .Scoped(scope)),
                    PointHandler.DynamicDraw(args => IO.lift(() => preview.Value.Map(static owned => owned.Value).Iter(shown => {
                        args.Display.DrawPoint(shown.At, color);
                        if (shown.Geometry is Mesh mesh)
                            args.Display.DrawMeshWires(mesh, color);
                        else if (shown.Geometry is SubD subd)
                            args.Display.DrawSubDWires(subd, color, thickness: 1f);
                    }))),
                ],
            },
            pick =>
                from picked in slider.Pick(request.Slide, pick.Pick.Point)
                from slide in IO.lift(picked.Map(static held => held.Slide).ToFin(Fault.Of(RhinoReason.Declined, pick.Pick.Point)))
                from value in Committed(slider, slide, slid)
                select value);

    [SupportedOSPlatform("macos27.0")]
    private static IO<T> Committed<TGeometry, T>(EdgeSlider slider, EdgeSlide slide, Func<TGeometry, EdgeSlide, IO<T>> slid) where TGeometry : GeometryBase =>
        slider.Slide<TGeometry>(slide).Bind(geometry => slid(geometry, slide));

    // --- [STAGES]

    public static IO<TValue> Stages<TStage, TValue>(TStage entry, Func<TStage, StageTransitions<TStage, TValue>, IO<StageStep<TStage, TValue>>> prompt) =>
        Monad.recur((Current: entry, Earlier: Seq<TStage>()), trail => StageStep<TStage, TValue>.Transition(trail, prompt)).As();

    // --- [WAITING]

    public static IO<T> Await<T>(RhinoDoc doc, string prompt, Option<string> progress, Func<IProgress<double>, IO<T>> work) =>
        (from getter in use(() => new GetCancel { ProgressReporting = progress.IsSome, ProgressMessage = Conversions.Unset(progress) })
         from answer in IO.liftAsync(async () => {
             getter.SetCommandPrompt(LocalText.Of(prompt).Local);
             Task<Fin<T>> running = Task.Run(() => Session.RunSafe(work(getter.Progress), getter.Token), getter.Token);
             Fin<Unit> waited = Results.Ended(getter.Wait(running, doc));
             return waited is Fin<Unit>.Fail(var error) ? error : await running.ConfigureAwait(false);
         })
         from value in IO.lift(answer)
         select value).Bracket();
}
