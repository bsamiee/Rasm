using System.Runtime.CompilerServices;
using Eto.Drawing;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parsing;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI.Animation;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union CanvasView(ObjectQuery, RectangleF, string);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CanvasViews {
    private static readonly ConditionalWeakTable<Canvas, Projection> s_navigation = [];

    extension(Canvas canvas) {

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
