using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;
using UnitsNet;

namespace Rasm.RhinoCommon.Commands;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ViewFrame(ViewportTarget Viewport, Plane ConstructionPlane);

public sealed record PointPick(Point3d Point, LengthUnit Unit, Option<ViewFrame> View);

public sealed record WorldPick(PointPick Pick, bool GotDefault, Option<Point3d> Base, Option<ObjRef> On, Option<PointSnap> Snap) {
    public Option<UnitsNet.Length> FromBase => Base.Map(start => Quantities.From(Pick.Point.DistanceTo(start), Pick.Unit));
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
    public sealed record Distance(bool Zero, Func<UnitsNet.Length, IO<T>> Then) : NumberEntry<T>(Zero);

    internal NumberEntry<TOut> Bind<TOut>(Func<T, IO<TOut>> next)
        => Switch<Func<T, IO<TOut>>, NumberEntry<TOut>>(
            next,
            plain: static (onward, plain) => new NumberEntry<TOut>.Plain(plain.Zero, value => plain.Then(value).Bind(onward)),
            distance: static (onward, distance) => new NumberEntry<TOut>.Distance(distance.Zero, value => distance.Then(value).Bind(onward)));
}

public sealed record NothingEntry<T>(Option<string> Shown, IO<T> Then) {
    internal NothingEntry<TOut> Bind<TOut>(Func<T, IO<TOut>> next) => new(Shown, Then.Bind(next));
}

public sealed record ColorEntry<T>(Option<Color> Default, Func<Color, IO<T>> Then);

public sealed record TimeoutEntry<T>(NodaTime.Duration Wait, IO<T> Then);

public sealed record ChangedEntry<T>(HostEvent<Unit> Signal, IO<T> Then);

public sealed record Accepts<T> {
    public Option<NothingEntry<T>> Nothing { get; init; }
    public Option<IO<T>> Undo { get; init; }
    public Option<Func<string, IO<T>>> String { get; init; }
    public Option<ColorEntry<T>> Color { get; init; }
    public Option<NumberEntry<T>> Number { get; init; }
    public Option<Func<PointPick, IO<T>>> Point { get; init; }
    public Option<TimeoutEntry<T>> Timeout { get; init; }
    public Option<ChangedEntry<T>> Changed { get; init; }
    public Option<Func<object, IO<T>>> Message { get; init; }
    public Option<Func<Error, IO<T>>> Refused { get; init; }

    internal Accepts<TOut> Bind<TOut>(Func<T, IO<TOut>> next)
        => new() {
            Nothing = Nothing.Map(entry => entry.Bind(next)),
            Undo = Undo.Map(then => then.Bind(next)),
            String = String.Map<Func<string, IO<TOut>>>(then => text => then(text).Bind(next)),
            Color = Color.Map(entry => new ColorEntry<TOut>(entry.Default, color => entry.Then(color).Bind(next))),
            Number = Number.Map(entry => entry.Bind(next)),
            Point = Point.Map<Func<PointPick, IO<TOut>>>(then => pick => then(pick).Bind(next)),
            Timeout = Timeout.Map(entry => new TimeoutEntry<TOut>(entry.Wait, entry.Then.Bind(next))),
            Changed = Changed.Map(entry => new ChangedEntry<TOut>(entry.Signal, entry.Then.Bind(next))),
            Message = Message.Map<Func<object, IO<TOut>>>(then => message => then(message).Bind(next)),
            Refused = Refused.Map<Func<Error, IO<TOut>>>(then => error => then(error).Bind(next)),
        };
}

[SmartEnum]
public sealed partial class TextEntry {
    public static readonly TextEntry Token = new(static getter => getter.Get());
    public static readonly TextEntry Literal = new(static getter => getter.GetLiteralString());

    [UseDelegateFromConstructor]
    internal partial GetResult Get(GetString getter);
}

internal sealed record Route<T>(GetResult Result, IO<T> Then) {
    public IO<Unit> Enable { get; init; } = IO.pure(unit);
}

[Flags]
internal enum PointHandlerFlags {
    None = 0,
    OnMouseUp = 1,
    FullFrame = 1 << 1,
}

public sealed class PointHandler {
    private readonly Func<GetPoint, PromptWake, IO<Unit>> _attach;

    private PointHandler(Func<GetPoint, PromptWake, IO<Unit>> attach, PointHandlerFlags flags)
        => (_attach, Flags) = (attach, flags);

    internal PointHandlerFlags Flags { get; }

    internal IO<Unit> Attach(GetPoint getter, PromptWake wake) => _attach(getter, wake);

    public static PointHandler MouseMove(Func<GetPointMouseEventArgs, Option<PointSnap>, IO<Unit>> handle)
        => Moving((getter, args) => PointSnap.Read(getter, args.Point).Bind(snap => handle(args, snap)));

    public static PointHandler MouseMove(Func<GetPointMouseEventArgs, IO<Unit>> handle)
        => Moving((_, args) => handle(args));

    private static PointHandler Moving(Func<GetPoint, GetPointMouseEventArgs, IO<Unit>> handle)
        => On<GetPointMouseEventArgs>(static (getter, handler) => getter.MouseMove += handler, static (getter, handler) => getter.MouseMove -= handler,
            (getter, args) => getter.InterruptMouseMove() ? IO.pure(unit) : handle(getter, args));

    public static PointHandler MouseDown(Func<GetPointMouseEventArgs, Option<PointSnap>, IO<Unit>> handle)
        => On<GetPointMouseEventArgs>(static (getter, handler) => getter.MouseDown += handler, static (getter, handler) => getter.MouseDown -= handler,
            (getter, args) => PointSnap.Read(getter, args.Point).Bind(snap => handle(args, snap)), PointHandlerFlags.OnMouseUp);

    public static PointHandler DynamicDraw(Func<GetPointDrawEventArgs, Option<PointSnap>, IO<Unit>> handle)
        => Drawing((getter, args) => PointSnap.Read(getter, args.CurrentPoint).Bind(snap => handle(args, snap)));

    public static PointHandler DynamicDraw(Func<GetPointDrawEventArgs, IO<Unit>> handle)
        => Drawing((_, args) => handle(args));

    private static PointHandler Drawing(Func<GetPoint, GetPointDrawEventArgs, IO<Unit>> handle)
        => On(static (getter, handler) => getter.DynamicDraw += handler, static (getter, handler) => getter.DynamicDraw -= handler, handle);

    public static PointHandler PostDraw(Func<DrawEventArgs, IO<Unit>> handle)
        => On<DrawEventArgs>(static (getter, handler) => getter.PostDrawObjects += handler, static (getter, handler) => getter.PostDrawObjects -= handler,
            (_, args) => handle(args), PointHandlerFlags.FullFrame);

    private static PointHandler On<TArgs>(
        Action<GetPoint, EventHandler<TArgs>> add, Action<GetPoint, EventHandler<TArgs>> remove, Func<GetPoint, TArgs, IO<Unit>> handle, PointHandlerFlags flags = PointHandlerFlags.None,
        [CallerArgumentExpression(nameof(add))] string label = "")
        => new((getter, wake) => Subscriptions.On<TArgs>(handler => add(getter, handler), handler => remove(getter, handler), label)
            .Within(args => IO.lift(() => handle(getter, args)).Bind(identity).Catch(wake.Fail).As()), flags);
}

public record GetterRequest<TGetter, T>(string Prompt) where TGetter : GetBaseClass {
    public Accepts<T> Accept { get; init; } = new();
    public Seq<OptionSpec<T>> Options { get; init; }
    public Seq<Func<TGetter, IO<Unit>>> Configure { get; init; }
    internal virtual bool Observes => false;
}

public sealed record PointRequest<T>(string Prompt) : GetterRequest<GetPoint, T>(Prompt) {
    public Option<Point3d> Default { get; init; }
    public bool OnMouseUp { get; init; }
    public Option<PointGuide> Guide { get; init; }
    public Option<Point3d> Base { get; init; }
    public Option<double> Distance { get; init; }
    public Seq<PointOption> NumberOptions { get; init => field = value.Strict(); }
    public Seq<Point3d> SnapPoints { get; init; }
    public Seq<Point3d> ConstructionPoints { get; init; }
    public Seq<PointHandler> Handlers { get; init; }
    internal override bool Observes => !Handlers.IsEmpty;
    internal PointHandlerFlags Flags => Handlers.Fold(OnMouseUp ? PointHandlerFlags.OnMouseUp : PointHandlerFlags.None, static (flags, handler) => flags | handler.Flags);
}

public sealed record EntryRequest<TGetter, TValue, T>(string Prompt) : GetterRequest<TGetter, T>(Prompt) where TGetter : GetBaseClass {
    public Option<TValue> Default { get; init; }
}

public sealed record ObjectRequest<T>(string Prompt) : GetterRequest<GetObject, T>(Prompt) {
    public Option<int> Minimum { get; init; } = 1;
    public SelectionEnd End { get; init; } = new SelectionEnd.AtCount(1);
    public Option<GeometryAttributeFilter> Attributes { get; init; }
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
        (TStage Current, Seq<TStage> Earlier) trail, Func<TStage, StageTransitions<TStage, TValue>, IO<StageStep<TStage, TValue>>> prompt)
        => prompt(trail.Current, Transitions(trail)).Bind(step => step.Switch(
            trail,
            advance: static (at, advance) => IO.pure(Next.Loop<(TStage Current, Seq<TStage> Earlier), TValue>((advance.Stage, advance.Undoable ? at.Current.Cons(at.Earlier) : at.Earlier))),
            back: static (_, back) => IO.pure(Next.Loop<(TStage Current, Seq<TStage> Earlier), TValue>((back.Stage, back.Earlier))),
            retry: static (at, retry) => IO.lift(() => RhinoApp.WriteLine(retry.Rejection.Messages())).Map(_ => Next.Loop<(TStage Current, Seq<TStage> Earlier), TValue>(at)),
            done: static (_, done) => IO.pure(Next.Done<(TStage Current, Seq<TStage> Earlier), TValue>(done.Value))));

    private static readonly Func<Error, IO<StageStep<TStage, TValue>>> s_retried = static error => IO.pure<StageStep<TStage, TValue>>(new Retry(error));

    private static StageTransitions<TStage, TValue> Transitions((TStage Current, Seq<TStage> Earlier) trail)
        => new(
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
    public override Transform CalculateTransform(RhinoViewport viewport, Point3d point)
        => calculate(viewport, new PointPick(point, Viewports.Units(document, Some(viewport)), Some(Getters.Located(viewport))));
}

internal sealed class PromptWake {
    private Error? _failure;

    public Option<Error> Failure => Optional(Volatile.Read(ref _failure));

    public IO<Unit> Fail(Error error)
        => IO.lift(() => Interlocked.CompareExchange(ref _failure, error, comparand: null) is null)
            .Bind(first => first ? Changed : IO.pure(unit));

    public IO<Unit> Changed => IO.lift(() => GetBaseClass.PostCustomMessage(this)).OnUiThread();

    public IO<T> Answer<T>(GetBaseClass getter, Accepts<T> accept)
        => Products.Of(getter.CustomMessage).Bind(message =>
            (ReferenceEquals(message, this) ? accept.Changed : None).Match(Some: static changed => changed.Then, None: () => Respond(message, accept.Message)));

    private static IO<T> Respond<T>(object message, Option<Func<object, IO<T>>> respond)
        => message switch {
            Error error => IO.fail<T>(error),
            _ => respond.Map(then => then(message)).IfNone(() => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, message.GetType()))),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class Getters {

    // --- [ROUTES]

    private static IO<T> Run<TBase, TGetter, T>(
        Func<TGetter> create, GetterRequest<TBase, T> request, RhinoDoc doc, Func<TGetter, PromptWake, IO<GetResult>> get, Func<TGetter, Seq<Route<T>>> own)
        where TBase : GetBaseClass
        where TGetter : TBase
        => (from getter in use(IO.lift(create), held => IO.lift(() => {
            held.Dispose();
            GC.KeepAlive(request);
        }))
            from wake in IO.lift(static () => new PromptWake())
            from prompted in IO.lift(() => getter.SetCommandPrompt(LocalText.Of(request.Prompt).Local))
            let accepted = Accepted(getter, request, doc, wake)
            from enabled in accepted.MapM(static route => route.Enable)
            from configured in request.Configure.MapM(configure => configure(getter))
            from result in CommandOptions.Using(getter, request.Options, chosen =>
                Routed(own(getter) + accepted + Seq(new Route<T>(GetResult.Option, chosen)),
                    request.Accept.Changed.Traverse(change => change.Signal.Attach(_ => wake.Changed)).As().Bind(_ => get(getter, wake)).Bracket(),
                    request.Prompt, request.Accept.Refused, wake))
            select result).Bracket();

    private static IO<T> Routed<T>(Seq<Route<T>> routes, IO<GetResult> get, string prompt, Option<Func<Error, IO<T>>> refused, PromptWake wake)
        => get.Bind(result => wake.Failure.Match(
            Some: IO.fail<T>,
            None: () => routes.Find(route => route.Result == result).Match(
                Some: route => result is GetResult.CustomMessage or GetResult.Timeout ? route.Then : refused.Map(refusal => route.Then | @catch(Refuses, refusal)).IfNone(route.Then),
                None: () => IO.fail<T>(result switch {
                    GetResult.Cancel => Errors.Cancelled,
                    GetResult.Nothing => Fault.Of(RhinoReason.Nothing, prompt),
                    GetResult.ExitRhino => Fault.Of(RhinoReason.Exited, prompt),
                    _ => Fault.Of(RhinoReason.Declined, (prompt, result)),
                }))));

    private static bool Refuses(Error error)
        => error.IsExpected && !error.IsCancellation && !Results.Ends(error);

    private static Seq<Route<T>> Accepted<TBase, T>(GetBaseClass getter, GetterRequest<TBase, T> request, RhinoDoc doc, PromptWake wake) where TBase : GetBaseClass
        => Seq(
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
                Enable = IO.lift(Conversions.Whole(timeout.Wait, NodaTime.Duration.FromMilliseconds(1))).Bind(milliseconds => IO.lift(() => getter.SetWaitDuration(milliseconds))),
            }),
            request.Observes || request.Accept.Changed.IsSome || request.Accept.Message.IsSome
                ? Some(new Route<T>(GetResult.CustomMessage, wake.Answer(getter, request.Accept)) { Enable = IO.lift(() => getter.AcceptCustomMessage(enable: true)) })
                : None)
            .Somes();

    private static IO<T> Numbered<T>(GetBaseClass getter, NumberEntry<T> number, RhinoDoc doc)
        => number.Switch(
            (Getter: getter, Doc: doc),
            plain: static (at, plain) => IO.lift(at.Getter.Number).Bind(plain.Then),
            distance: static (at, distance) => IO.lift(() => Quantities.From(at.Getter.Number(), Viewports.Units(at.Doc, Optional(at.Getter.View()).Map(static view => view.ActiveViewport)))).Bind(distance.Then));

    // --- [POINTS]

    public static IO<T> Point<T>(RhinoDoc doc, PointRequest<T> request, Func<WorldPick, IO<T>> picked)
        => Pointed(static () => new GetPoint(), doc, request, getter => getter.Get(request.Flags.HasFlag(PointHandlerFlags.OnMouseUp)), getter => new Route<T>(GetResult.Point, World(getter, doc, picked)));

    public static IO<T> WindowPoint<T>(RhinoDoc doc, PointRequest<T> request, Func<WindowPick, IO<T>> picked)
        => Pointed(
            static () => new GetPoint(),
            doc,
            request,
            getter => getter.Get(request.Flags.HasFlag(PointHandlerFlags.OnMouseUp), get2DPoint: true),
            getter => new Route<T>(GetResult.Point2d, IO.lift(() => new WindowPick(getter.Point2d(), Optional(getter.View()).Map(static view => Located(view.ActiveViewport)))).Bind(picked)));

    public static IO<T> Transformed<T>(
        RhinoDoc doc, PointRequest<T> request, TransformObjectList objects, Func<RhinoViewport, PointPick, Transform> calculate, Func<TransformPick, IO<T>> picked)
        => Pointed(
            () => new CallbackGetTransform(doc, calculate),
            doc,
            request,
            getter => {
                getter.AddTransformObjects(objects);
                return getter.GetXform();
            },
            getter => new Route<T>(GetResult.Point, World(getter, doc, pick => picked(new TransformPick(pick, getter.HaveTransform ? Some(getter.Transform) : None)))));

    private static IO<T> Pointed<TGetter, T>(Func<TGetter> create, RhinoDoc doc, PointRequest<T> request, Func<TGetter, GetResult> get, Func<TGetter, Route<T>> answered)
        where TGetter : GetPoint
        => Run(
            create,
            request,
            doc,
            (getter, wake) =>
                from guide in request.Guide.Match(
                    Some: guide => OperatingSystem.IsMacOSVersionAtLeast(27)
                        ? guide.Configure(getter, request.Base, request.Distance)
                        : IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, guide)),
                    None: () => IO.lift(() => {
                        request.Base.Iter(point => getter.SetBasePoint(point, showDistanceInStatusBar: true));
                        request.Distance.Iter(distance => getter.ConstrainDistanceFromBasePoint(distance));
                    }))
                from options in request.NumberOptions.MapM(option => option.Attach(getter))
                from handlers in request.Handlers.MapM(handler => handler.Attach(getter, wake))
                from result in IO.lift(() => {
                    getter.FullFrameRedrawDuringGet |= request.Flags.HasFlag(PointHandlerFlags.FullFrame);
                    request.SnapPoints.Iter(point => getter.AddSnapPoint(point));
                    request.ConstructionPoints.Iter(point => getter.AddConstructionPoint(point));
                    request.Default.Iter(getter.SetDefaultPoint);
                    return get(getter);
                })
                select result,
            getter => Seq(answered(getter)));

    private static IO<T> World<T>(GetPoint getter, RhinoDoc doc, Func<WorldPick, IO<T>> picked)
        => from reference in Products.Acquired(Products.Maybe(() => getter.PointOnObject()))
           from pick in Pick(getter, doc)
           from snap in PointSnap.Read(getter, pick.Point)
           from value in picked(new WorldPick(pick, getter.GotDefault(), Conversions.Present(getter.TryGetBasePoint(out Point3d start), start), reference, snap))
           select value;

    private static IO<PointPick> Pick(GetBaseClass getter, RhinoDoc doc)
        => IO.lift(() => Optional(getter.View()).Map(static view => view.ActiveViewport)).Map(viewport => new PointPick(getter.Point(), Viewports.Units(doc, viewport), viewport.Map(Located)));

    internal static ViewFrame Located(RhinoViewport viewport) => new(new ViewportTarget.Id(viewport.Id), viewport.ConstructionPlane());

    // --- [OBJECTS]

    public static IO<T> Objects<T>(RhinoDoc doc, ObjectRequest<T> request, Func<Seq<ObjRef>, IO<T>> selected)
        => Picked(doc, request, getter => Products.Acquired(Products.Many(() => getter.Objects())).Bind(selected));

    private static IO<T> Picked<T>(RhinoDoc doc, ObjectRequest<T> request, Func<GetObject, IO<T>> picked)
        => Run(
            static () => new GetObject(),
            request,
            doc,
            (getter, _) => IO.lift(() => {
                request.Attributes.Iter(attributes => getter.GeometryAttributeFilter = attributes);
                getter.AcceptEnterWhenDone(request.End.Map(onEnter: true, atMinimum: false, atCount: false));
                return getter.GetMultiple(
                    request.Minimum.IfNone(0),
                    request.End.Switch(onEnter: static _ => 0, atMinimum: static _ => -1, atCount: static count => count.Maximum));
            }),
            getter => Seq(new Route<T>(GetResult.Object, picked(getter))));

    // --- [ENTRIES]

    public static IO<T> Number<T>(RhinoDoc doc, EntryRequest<GetNumber, double, T> request, Func<Entered<double>, IO<T>> entered)
        => Entry(static () => new GetNumber(), doc, request, static (getter, value) => getter.SetDefaultNumber(value), static getter => getter.Get(), GetResult.Number, static getter => getter.Number(), entered);

    public static IO<T> Integer<T>(RhinoDoc doc, EntryRequest<GetInteger, int, T> request, Func<Entered<int>, IO<T>> entered)
        => Entry(static () => new GetInteger(), doc, request, static (getter, value) => getter.SetDefaultInteger(value), static getter => getter.Get(), GetResult.Number, static getter => getter.Number(), entered);

    public static IO<T> Distance<T>(RhinoDoc doc, EntryRequest<GetNumber, UnitsNet.Length, T> request, Func<Entered<UnitsNet.Length>, IO<T>> entered)
        => IO.lift(() => Viewports.Units(doc, Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport))).Bind(space => Entry(
            static () => new GetNumber(), doc, request, (getter, value) => getter.SetDefaultNumber(Quantities.As(value, space)), static getter => getter.Get(), GetResult.Number,
            getter => Quantities.From(getter.Number(), space), entered));

    public static IO<T> Text<T>(RhinoDoc doc, EntryRequest<GetString, string, T> request, TextEntry entry, Func<Entered<string>, IO<T>> entered)
        => Entry(static () => new GetString(), doc, request, static (getter, value) => getter.SetDefaultString(value), entry.Get, GetResult.String,
            static getter => getter.StringResult(), entered);

    public static IO<T> Choice<T>(RhinoDoc doc, GetterRequest<GetOption, T> request)
        => Run(static () => new GetOption(), request, doc, static (getter, _) => IO.lift(getter.Get), static _ => Seq<Route<T>>());

    private static IO<T> Entry<TGetter, TValue, T>(
        Func<TGetter> create, RhinoDoc doc, EntryRequest<TGetter, TValue, T> request, Action<TGetter, TValue> seed, Func<TGetter, GetResult> get, GetResult answered,
        Func<TGetter, TValue> read, Func<Entered<TValue>, IO<T>> entered) where TGetter : GetBaseClass
        => Run(
            create,
            request,
            doc,
            (getter, _) => IO.lift(() => {
                request.Default.Iter(value => seed(getter, value));
                return get(getter);
            }),
            getter => Seq(new Route<T>(answered, IO.lift(() => new Entered<TValue>(read(getter), getter.GotDefault())).Bind(entered))));

    // --- [DRAGS]

    public static IO<T> DragList<T>(Seq<ObjRef> references, bool feedback, Func<TransformObjectList, IO<T>> body)
        => Listed(list => IO.lift(() => references.Iter(list.Add)), feedback, body);

    public static IO<T> DragList<T>(RhinoDoc doc, ObjectRequest<T> request, bool allowGrips, bool feedback, Func<TransformObjectList, IO<T>> body)
        => Picked(doc, request, getter => Listed(list => Products.Accepted(() => list.AddObjects(getter, allowGrips) > 0), feedback, body));

    private static IO<T> Listed<T>(Func<TransformObjectList, IO<Unit>> fill, bool feedback, Func<TransformObjectList, IO<T>> body)
        => (from list in use(() => new TransformObjectList { DisplayFeedbackEnabled = feedback })
            from filled in fill(list)
            from value in body(list)
            select value).Bracket();

    // --- [STAGES]

    public static IO<TValue> Stages<TStage, TValue>(TStage entry, Func<TStage, StageTransitions<TStage, TValue>, IO<StageStep<TStage, TValue>>> prompt)
        => Monad.recur((Current: entry, Earlier: Seq<TStage>()), trail => StageStep<TStage, TValue>.Transition(trail, prompt)).As();

    public static IO<TValue> Menu<TStage, TValue>(
        RhinoDoc doc, string prompt, TStage entry, Func<TStage, StageTransitions<TStage, TValue>, Seq<OptionSpec<StageStep<TStage, TValue>>>> options, Func<TStage, TValue> finished)
        => Stages<TStage, TValue>(entry, (stage, transitions) => Choice(doc, new GetterRequest<GetOption, StageStep<TStage, TValue>>(prompt) {
            Accept = transitions.Accept with { Nothing = Some(new NothingEntry<StageStep<TStage, TValue>>(None, transitions.Done(finished(stage)))) },
            Options = options(stage, transitions),
        }));

    // --- [WAITING]

    public static IO<T> Await<T>(RhinoDoc doc, string prompt, Option<string> progress, Func<IProgress<double>, IO<T>> work)
        => (from getter in use(() => new GetCancel { ProgressReporting = progress.IsSome, ProgressMessage = Conversions.Unset(progress) })
            from answer in IO.liftAsync(async () => {
                getter.SetCommandPrompt(LocalText.Of(prompt).Local);
                Task<Fin<T>> running = Task.Run(() => Session.RunSafe(work(getter.Progress), getter.Token), getter.Token);
                Fin<Unit> waited = Results.Ended(getter.Wait(running, doc));
                return waited is Fin<Unit>.Fail(var error) ? error : await running.ConfigureAwait(false);
            })
            from value in IO.lift(answer)
            select value).Bracket();
}
