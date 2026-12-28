using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using Eto.Drawing;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Parsing;
using Grasshopper2.SpecialObjects;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI.Animation;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Rasm.Editing;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Panels;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union CanvasView(ObjectQuery, RectangleF, string);

[SmartEnum]
public sealed partial class CanvasPass {
    public static readonly CanvasPass BeforeBackground = new(static canvas => HostEvent.Of<EventHandler<CanvasBackgroundPaintEventArgs>, CanvasPaintEventArgs>(
        handler => canvas.BeforePaintBackground += handler, handler => canvas.BeforePaintBackground -= handler, static deliver => (_, args) => deliver(args)));
    public static readonly CanvasPass AfterBackground = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintBackground += handler, handler => canvas.AfterPaintBackground -= handler));
    public static readonly CanvasPass BeforeGroups = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.BeforePaintGroups += handler, handler => canvas.BeforePaintGroups -= handler));
    public static readonly CanvasPass AfterGroups = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintGroups += handler, handler => canvas.AfterPaintGroups -= handler));
    public static readonly CanvasPass BeforeWires = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.BeforePaintWires += handler, handler => canvas.BeforePaintWires -= handler));
    public static readonly CanvasPass AfterWires = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintWires += handler, handler => canvas.AfterPaintWires -= handler));
    public static readonly CanvasPass BeforeObjects = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.BeforePaintObjects += handler, handler => canvas.BeforePaintObjects -= handler));
    public static readonly CanvasPass AfterObjects = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintObjects += handler, handler => canvas.AfterPaintObjects -= handler));

    public bool Replaceable => this == BeforeBackground;

    [UseDelegateFromConstructor]
    public partial HostEvent<CanvasPaintEventArgs> Of(Canvas canvas);

    internal IO<Unit> Within(Canvas canvas, Action<CanvasPaintEventArgs> paint)
        => Scopes.Released(IO.lift(canvas.ScheduleRedraw).OnMainThread) >> Of(canvas).Within(args => IO.lift(() => {
            using IDisposable projection = args.Graphics.ProjectionState();
            paint(args);
        })) >> IO.lift(canvas.ScheduleRedraw);

    internal IO<Unit> Within(Canvas canvas, Action<CanvasPaintEventArgs, Document> paint)
        => Within(canvas, args => Optional(args.Canvas.Document).Iter(document => paint(args, document)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CanvasOperations {
    private static readonly ConditionalWeakTable<Canvas, Projection> s_navigation = [];

    extension(Canvas canvas) {

        // --- [DOCUMENTS]

        public IO<Unit> InDocument(Func<Document, IO<Unit>> attach)
            => Scopes.Attached(
                from scope in IO.env
                let subscription = new Attachment<Document>(attach)
                let open = IO.lift(() => canvas.Document).Bind(subscription.Set).OnMainThread.Scoped(Some(scope))
                from released in Scopes.Released(subscription.Set(target: null).OnMainThread)
                from changed in DocumentChanged(canvas).Within(_ => open)
                from mounted in open
                select unit).OnMainThread;

        public IO<Unit> Respond(IResponsive responsive)
            => Scopes.Acquired(
                IO.lift(() => Fault.Unless(!canvas.ResponsivesBackwards.Any(item => ReferenceEquals(item, responsive)), RhinoReason.Taken, responsive))
                    >> IO.lift(() => canvas.RegisterIResponsive(responsive)),
                _ => (IO.lift(() => canvas.PopFocus(responsive)).Map(unit) >> IO.lift(() => canvas.UnregisterIResponsive(responsive))).OnMainThread).Map(unit).OnMainThread;

        // --- [DRAWING]

        public IO<Unit> Draw(CanvasPass pass, Action<Context, Skin> paint, bool replaces = false, bool controlSpace = false, Option<HostEvent<Unit>> redraw = default)
            => Scopes.Attached(IO.lift(Fault.Unless(!replaces || pass.Replaceable, RhinoReason.Unsupported, pass))
                >> pass.Within(canvas, args => {
                    paint(controlSpace ? args.Graphics.ControlContext : args.Graphics.ContentContext, args.Skin);
                    _ = Optional(args as CanvasBackgroundPaintEventArgs).Filter(_ => replaces).Iter(static background => background.OverrideDefaultPainting());
                })
                >> Redrawn(canvas, redraw)).OnMainThread;

        public IO<Unit> Mark(Func<IDocumentObject, Option<Action<Context, Skin>>> mark, Option<ObjectQuery> objects = default, Option<HostEvent<Unit>> redraw = default)
            => Scopes.Attached(CanvasPass.AfterObjects.Within(canvas, (args, document) => {
                Context context = args.Graphics.ContentContext;
                RectangleF visible = canvas.VisibleFrame;
                _ = objects.IfNone(ObjectQuery.Everything).Find(document).Filter(item => item.Attributes.Intersects(visible)).Choose(mark).Iter(draw => draw(context, args.Skin));
            }) >> Redrawn(canvas, redraw)).OnMainThread;

        public IO<Unit> Highlight(Func<Seq<WireEnds>> wires, float glow = 4f, Option<HostEvent<Unit>> redraw = default)
            => Scopes.Attached(IO.lift(() => Fault.Unless(float.IsFinite(glow) && glow >= 0f, RhinoReason.OutOfRange, glow)
                .Map(_ => {
                    Option<WireTrace> prior = None;
                    return CanvasPass.BeforeWires.Within(canvas, (args, document) => {
                        WireTrace trace = Traced(document, wires(), prior);
                        prior = Some(trace);
                        Drawn(args, canvas.VisibleFrame, trace, glow);
                    });
                })).Flatten() >> Redrawn(canvas, redraw)).OnMainThread;

        // --- [PERMISSIONS]

        public IO<Unit> Deny(params Seq<Expression<Func<CanvasActions, bool>>> permissions)
            => Scopes.Attached(permissions.IsEmpty ? unitIO : CanvasRestriction.Of(canvas, permissions)).OnMainThread;

        public IO<Unit> FilterWires(Func<IParameter, IParameter, bool> allowed, Func<IParameter, IParameter, bool> kept)
            => Scopes.Attached(
                from actions in IO.lift(() => canvas.AllowedActions)
                let making = Optional(actions.MakeWireFilter)
                let deleting = Optional(actions.DeleteWireFilter)
                from made in Scopes.Changed(() => actions.MakeWireFilter, value => actions.MakeWireFilter = value,
                    wire => Session.Run(IO.lift(() => making.ForAll(prior => prior(wire)) && allowed(wire.source, wire.target))).IfFail(alternative: false))
                from guarded in Scopes.Changed(() => actions.DeleteWireFilter, value => actions.DeleteWireFilter = value,
                    wire => Session.Run(IO.lift(() => deleting.Exists(prior => prior(wire)) || kept(wire.source, wire.target))).IfFail(alternative: true))
                from restricted in CanvasRestriction.Of(canvas, [static actions => actions.AllowModifyWire, static actions => actions.AllowWireMenu])
                select unit).OnMainThread;

        public IO<Unit> Nudge(IO<bool> enabled)
            => Scopes.Attached(IO.lift(() => new CanvasNudging(canvas, enabled)).Bind(static nudging => nudging.Attached)).OnMainThread;

        // --- [VIEWS]

        public IO<RectangleF> FrameOf(CanvasView view)
            => IO.lift(Fin<RectangleF> () => view switch {
                RectangleF frame => frame,
                ObjectQuery query => Conversions.Required(canvas.Document, subject: query).Bind<RectangleF>(document => query.Find(document) switch {
                    [] => Fault.Of(RhinoReason.Missing, query),
                    var rows => rows.Map(static item => item.Attributes.AggregateBounds).BoundingBox(),
                }),
                string name => Conversions.Required(canvas.Document, subject: name).Bind(document => Named(document, name)
                    .Bind(found => Conversions.Present(found.ResolveRectangle(document, out RectangleF frame), frame).ToFin(Fault.Of(RhinoReason.Missing, name)))),
                null => Fault.Of(RhinoReason.Missing, nameof(CanvasView)),
            }).Bind(static frame => IO.lift(Fault.Unless(Usable(frame), RhinoReason.OutOfRange, frame)).Map(_ => frame)).OnMainThread;

        public IO<Unit> ShowView(CanvasView view, TimeProvider clock, float margin = 20f, Option<(float Min, float Max)> zoom = default,
            Option<NodaTime.Duration> duration = default, Motion motion = Motion.EaseInOut)
            => (from document in IO.lift(() => canvas.Document)
                from bounds in canvas.FrameOf(view)
                let limits = zoom.IfNone(() => (Min: canvas.MinimumZoom, Max: float.Clamp(float.Max(1f, canvas.Projection.Zoom), canvas.MinimumZoom, canvas.MaximumZoom)))
                let frame = bounds.AdjustSides(margin)
                let viewport = new RectangleF(canvas.Size)
                let span = duration.Map(static stated => stated.ToTimeSpan()).IfNone(() => Animators.DurationToTimeSpan(Grasshopper2.UI.Animation.Duration.Normal))
                from ready in IO.lift(Fault.Unless(margin is >= 0f and < float.PositiveInfinity && HasArea(frame) && HasArea(viewport)
                    && limits.Min is > 0f and < float.PositiveInfinity && limits.Max is > 0f and < float.PositiveInfinity
                    && limits.Min <= limits.Max && span >= TimeSpan.Zero,
                    RhinoReason.OutOfRange, (frame, viewport, limits, span)))
                from present in IO.lift(Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document?.Identity))
                let start = canvas.Projection
                let destination = start.SetFrame(viewport, frame, limits.Min, limits.Max)
                from tracked in IO.lift(() => s_navigation.AddOrUpdate(canvas, destination))
                let flight = new Flight(clock, canvas, document, canvas.Size, start, destination, span, motion)
                from shown in span == TimeSpan.Zero || !Grasshopper2.Settings.Animations.Value
                    ? IO.lift(() => Projected(canvas, destination)).Map(unit)
                    : flight.Navigate
                select unit).OnMainThread;

        public IO<NamedView> SaveView(CanvasView view, string name, string category = "")
            => (from document in IO.lift(() => Conversions.Required(canvas.Document, subject: name))
                from titled in IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(name), RhinoReason.Invalid, name))
                from saved in view switch {
                    ObjectQuery query => IO.lift(Fin<NamedView> () => query.Find(document).Map(static item => item.InstanceId) switch {
                        [] => Fault.Of(RhinoReason.Missing, query),
                        var items => new NamedView(category, name, items),
                    }),
                    string prior => IO.lift(() => Named(document, prior).Map(held => held.Frame is { } frame
                        ? new NamedView(category, name, frame) : new NamedView(category, name, held.Objects))),
                    RectangleF or null => canvas.FrameOf(view).Map(frame => new NamedView(category, name, frame)),
                }
                from added in IO.lift(() => Fault.Unless(ReferenceEquals(document, canvas.Document) && document.NamedViews.Add(saved), RhinoReason.Declined, name))
                from modified in IO.lift(document.Modify)
                select saved).OnMainThread;

        public IO<Unit> RemoveView(string name)
            => (from document in IO.lift(() => Conversions.Required(canvas.Document, subject: name))
                from removed in IO.lift(() => Fault.Unless(document.NamedViews.Remove(name), RhinoReason.Missing, name))
                from modified in IO.lift(document.Modify)
                select unit).OnMainThread;

        public IO<Bitmap> CaptureView(Size size, Option<CanvasView> view = default, bool background = true, bool wires = true, bool messages = true)
            => (from sized in IO.lift(() => Fault.Unless(size is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, size))
                from document in IO.lift(() => Conversions.Required(canvas.Document, subject: size))
                from frame in canvas.FrameOf(view.IfNone(() => canvas.VisibleFrame))
                from visible in IO.lift(Fault.Unless(HasArea(frame), RhinoReason.OutOfRange, frame))
                from present in IO.lift(Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document.Identity))
                from bitmap in IO.lift(() => Optional(canvas.DrawToBitmap(frame, size.Width, size.Height, background, wires, messages))
                    .ToFin(Fault.Of(RhinoReason.Unfinished, frame)))
                select bitmap).OnMainThread;

        // --- [EDITS]

        public IO<Unit> EditInline<T>(IDocumentObject owner, RectangleF frame, Pear<T> initial, Func<Pear<T>, Fin<Seq<DocumentEdit>>> edits, string? constructor = null) where T : notnull
            => (from assistant in IO.lift(static () => Conversions.Required(TypeAssistantServer.Find<T>(), subject: typeof(T).Name))
                from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.Nomen.Name))
                let present = IO.lift(() => Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document.Identity)
                    .Bind(_ => Fault.Unless(ReferenceEquals(document, owner.Document)
                        && ReferenceEquals(document.Objects.Find(owner.InstanceId), owner), RhinoReason.Mismatched, owner.InstanceId)))
                from matched in present
                from sized in IO.lift(Fault.Unless(HasArea(frame), RhinoReason.OutOfRange, frame))
                from shown in IO.lift(() => Opened(canvas, owner, frame, initial, edits, constructor, assistant, document, present))
                select unit).OnMainThread;

        // --- [INTERFACES]

        public IO<Unit> Show<TState>(Interface<TState> declaration, Func<Document, StateSource<TState>> state, TimeProvider clock,
            Func<Document, HashMap<Key, Guid>>? targets = null, Option<Key> layoutKey = default) where TState : notnull
            => canvas.InDocument(document => CanvasPaneHost.Opened(canvas, document, declaration, state(document), clock, targets ?? (static _ => []), layoutKey));

        public IO<Unit> Float(FloatingCommand command) => Scopes.Attached(FloatingCommand.Attached(canvas, command)).OnMainThread;
    }

    // --- [CHANGES]

    internal static SelectionResult Pick(IDocumentObject owner, PointF position) {
        Document document = owner.Document;
        SelectionResult pick = new(document, position);
        pick.SetPickedObject(owner, owner is not GroupObject && (owner is not IPin
            || !document.Objects.ObjectsByDrawOrder(includeForeground: false, includeBackground: true).Any(item => ReferenceEquals(item, owner))));
        return pick;
    }

    internal static HostEvent<Unit> DocumentChanged(Canvas canvas)
        => HostEvent.Of<EventHandler, Unit>(handler => canvas.DocumentChanged += handler, handler => canvas.DocumentChanged -= handler,
            static deliver => (_, _) => deliver(unit));

    internal static IO<Unit> Follow(Canvas canvas, IO<Unit> refresh)
        => DocumentChanged(canvas).Within(_ => refresh) >> canvas.InDocument(document => ModelChanged(canvas, document).PerTurn().Within(_ => refresh));

    internal static HostEvent<Unit> ModelChanged(Canvas canvas, Document document)
        => document.Undo.Changed
            + HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStarted += handler, handler => document.Solution.SolutionStarted -= handler).Signal()
            + HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler, handler => document.Solution.SolutionStopped -= handler).Signal()
            + HostEvent.Of<EventHandler, Unit>(handler => canvas.DocumentModified += handler, handler => canvas.DocumentModified -= handler,
                static deliver => (_, _) => deliver(unit))
            + HostEvent.Of<ObjectEventArgs>(handler => document.Objects.ObjectLayoutChanged += handler, handler => document.Objects.ObjectLayoutChanged -= handler).Signal()
            + HostEvent.Of<ObjectNameEventArgs>(handler => document.Objects.ObjectNameChanged += handler, handler => document.Objects.ObjectNameChanged -= handler).Signal()
            + HostEvent.Of<ObjectEventArgs>(handler => document.Objects.ObjectEnabledChanged += handler, handler => document.Objects.ObjectEnabledChanged -= handler).Signal()
            + HostEvent.Of<ObjectEventArgs>(handler => document.Objects.ObjectSelectionChanged += handler, handler => document.Objects.ObjectSelectionChanged -= handler).Signal()
            + HostEvent.Of<AfterAddObjectEventArgs>(handler => document.Objects.ObjectAdded += handler, handler => document.Objects.ObjectAdded -= handler).Signal()
            + HostEvent.Of<AfterRemoveObjectEventArgs>(handler => document.Objects.ObjectRemoved += handler, handler => document.Objects.ObjectRemoved -= handler).Signal();

    // --- [REDRAWING]

    private static IO<Unit> Redrawn(Canvas canvas, Option<HostEvent<Unit>> changed)
        => changed.Traverse(source => source.PerTurn().Within(_ => IO.lift(canvas.ScheduleRedraw))).As().Map(unit);

    // --- [WIRES]

    private sealed record WireTrace(Document Document, HashMap<WireEnds, (WireKind Kind, WireShape Shape)> Shapes);

    private static WireTrace Traced(Document document, Seq<WireEnds> wires, Option<WireTrace> prior) {
        Type? kind = WireShape.ShapeType;
        HashMap<WireEnds, (WireKind Kind, WireShape Shape)> reusable = prior
            .Filter(held => kind is null && ReferenceEquals(held.Document, document)).Map(static held => held.Shapes).IfNone([]);
        return new(document, toHashMap(wires.Distinct().Choose(ends =>
            from sockets in WireRoute.Sockets(document, ends)
            let outlet = sockets.Source
            let inlet = sockets.Target
            let shape = reusable.Find(ends).Map(static row => row.Shape)
                .Filter(held => held is WireShapeDefault && held.Source == outlet.Outlet && held.Target == inlet.Inlet)
                .IfNone(() => kind == typeof(RoutedWire)
                    ? new RoutedWire(WireRoute.Installed, outlet.Outlet, inlet.Inlet, Some((outlet.Owner, inlet.Owner)))
                    : WireShape.Create(outlet, inlet))
            select (ends, (WiresSkin.ResolveKind(outlet.Owner, inlet.Owner), shape)))));
    }

    private static void Drawn(CanvasPaintEventArgs args, RectangleF visible, WireTrace trace, float glow) {
        WiresSkin skin = args.Skin.Wires;
        Graphics graphics = args.Graphics.Content;
        toSeq(trace.Shapes.Values.Where(row => row.Shape.Bounds.AdjustSides((skin[row.Kind].Outer.Width + glow) / 2f).Intersects(visible))
                .GroupBy(static row => row.Kind, static row => row.Shape))
            .Iter(group => {
                using Pen pen = new(skin.Glow, skin[group.Key].Outer.Width + glow);
                toSeq(group).Iter(shape => shape.Draw(graphics, pen));
            });
    }

    // --- [NAVIGATION]

    private sealed record Flight(TimeProvider Clock, Canvas Canvas, Document? Document, Size Size, Projection Start, Projection Destination, TimeSpan Span, Motion Motion) {
        internal IO<Unit> Navigate
            => IO.lift(Clock.GetTimestamp).Bind(began =>
                Monad.recur(Start, written => MainLoop.Turn >> IO.lift(() => Stepped(written, began)).OnMainThread).As());

        private Fin<Next<Projection, Unit>> Stepped(Projection written, long began)
            => (s_navigation.TryGetValue(Canvas, out Projection? latest) && ReferenceEquals(latest, Destination)
                && ReferenceEquals(Canvas.Document, Document) && Canvas.Size == Size && ReferenceEquals(Canvas.Projection, written),
                Clock.GetElapsedTime(began) / Span) switch {
                    (false, _) => Errors.Cancelled,
                    (true, >= 1d) => ignore(Projected(Canvas, Destination)).Return(Next.Done<Projection, Unit>(unit)),
                    (true, var elapsed) => Next.Loop<Projection, Unit>(Projected(Canvas, Projection.Interpolate(Start, Destination, (float)MotionEquations.Blend(Motion, elapsed)))),
                };
    }

    private static Projection Projected(Canvas canvas, Projection next) {
        canvas.Projection = next;
        canvas.ScheduleRedraw();
        return canvas.Projection;
    }

    // --- [FRAMES]

    private static Fin<NamedView> Named(Document document, string name)
        => Optional(document.NamedViews.Views.FirstOrDefault(view => string.Equals(view.Name, name, StringComparison.OrdinalIgnoreCase)))
            .ToFin(Fault.Of(RhinoReason.Missing, name));

    private static bool Usable(RectangleF frame)
        => float.IsFinite(frame.Left) && float.IsFinite(frame.Top) && float.IsFinite(frame.Right) && float.IsFinite(frame.Bottom)
            && frame.Width >= 0f && frame.Height >= 0f;

    private static bool HasArea(RectangleF frame) => Usable(frame) && frame is { Width: > 0f, Height: > 0f };

    // --- [EDITING]

    private static void Opened<T>(Canvas canvas, IDocumentObject owner, RectangleF frame, Pear<T> initial, Func<Pear<T>, Fin<Seq<DocumentEdit>>> edits, string? constructor,
        ITypeAssistant<T> assistant, Document document, IO<Unit> present) where T : notnull {
        T current = initial.Item;
        Atom<(T Value, Option<EditResult> Preview)> state = Atom((current, Option<EditResult>.None));
        canvas.ShowInlineEditor(frame, assistant.Format(current), Accept,
            () => ignore(Session.Run(state.Value.Preview.Traverse(held => held.Withdraw.Bind(undone =>
                IO.lift(Fault.Unless(undone, RhinoReason.Mismatched, owner.InstanceId)))).As())));

        IO<Unit> Change(Pear<T> value)
            => (from planned in assistant.Same(current, value.Item) ? IO.pure(Seq<DocumentEdit>()) : IO.lift(() => edits(value))
                from matched in present
                from preview in document.ReplaceEdit(state.Value.Preview, ("Edit", owner.Nomen.Name), planned.Strict())
                from kept in state.SwapIO(_ => (value.Item, preview))
                select unit).Uninterrupted;

        IResult Accept(string text)
            => Session.Run(
                from matched in present
                from parsed in IO.lift(() => ParameterValue.Parse(assistant, text, initial, constructor))
                from updated in when(!assistant.Same(parsed.Item, state.Value.Value), Change(parsed)).As()
                select Result<T>.Succeed(parsed.Item, text)).IfFail(error => Result<T>.Fail(
                    string.Join(Environment.NewLine, error.FoldM(static leaf => Seq(leaf.Inner.IfNone(leaf).Message)).As()), text));
    }
}
