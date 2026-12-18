using System.Diagnostics;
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

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public closed record CanvasView {

    // --- [CASES]

    public sealed record Objects(ObjectQuery Query) : CanvasView;

    public sealed record Region(RectangleF Box) : CanvasView;

    public sealed record Named(string Name) : CanvasView {
        public IO<Unit> Remove(Canvas canvas)
            => (from document in IO.lift(() => Conversions.Required(canvas.Document, subject: Name))
                from removed in IO.lift(() => Fault.Unless(document.NamedViews.Remove(Name), RhinoReason.Missing, Name))
                from modified in IO.lift(document.Modify)
                select unit).OnMainThread;
    }

    public sealed record Current : CanvasView;

    private static readonly ConditionalWeakTable<Canvas, Ref<long>> s_navigation = [];

    // --- [VIEWING]

    public IO<Unit> Show(Canvas canvas, float margin = 20f, Option<(float Min, float Max)> zoom = default, Option<TimeSpan> duration = default,
        Motion motion = Motion.EaseInOut)
        => (from document in IO.lift(() => canvas.Document)
            from bounds in Bounds(canvas)
            let limits = zoom.IfNone(() => (Min: canvas.MinimumZoom, Max: float.Clamp(float.Max(1f, canvas.Projection.Zoom), canvas.MinimumZoom, canvas.MaximumZoom)))
            let frame = bounds.AdjustSides(margin)
            let viewport = new RectangleF(canvas.Size)
            let span = duration.IfNone(() => TimeSpan.FromMilliseconds((double)Duration.Normal))
            from ready in IO.lift(Fault.Unless(margin is >= 0f and < float.PositiveInfinity && HasArea(frame) && HasArea(viewport)
                && limits.Min is > 0f and < float.PositiveInfinity && limits.Max is > 0f and < float.PositiveInfinity
                && limits.Min <= limits.Max && span >= TimeSpan.Zero,
                RhinoReason.OutOfRange, (frame, viewport, limits, span)))
            from present in IO.lift(Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document?.Identity))
            let start = canvas.Projection
            let destination = start.SetFrame(viewport, frame, limits.Min, limits.Max)
            let counter = s_navigation.GetValue(canvas, static _ => Ref(0L))
            from revision in counter.SwapIO(static value => value + 1)
            let flight = new Flight(canvas, document, canvas.Size, start, destination, span, motion, counter, revision)
            from shown in span == TimeSpan.Zero || !Grasshopper2.Settings.Animations.Value
                ? IO.lift(() => Projected(canvas, destination)).Map(unit)
                : flight.Navigate
            select unit).OnMainThread;

    private sealed record Flight(Canvas Canvas, Document? Document, Size Size, Projection Start, Projection Destination, TimeSpan Span, Motion Motion,
        Ref<long> Counter, long Revision) {
        internal IO<Unit> Navigate
            => from began in IO.lift(Stopwatch.GetTimestamp)
               from moved in Monad.recur(Start, written => MainLoop.Turn >> IO.lift(() => Stepped(written, began)).OnMainThread).As()
               select moved;

        private bool Current(Projection written)
            => Counter.Value == Revision && ReferenceEquals(Canvas.Document, Document) && Canvas.Size == Size && ReferenceEquals(Canvas.Projection, written);

        private Fin<Next<Projection, Unit>> Stepped(Projection written, long began)
            => (Current(written), Stopwatch.GetElapsedTime(began) / Span) switch {
                (false, _) => Errors.Cancelled,
                (true, >= 1d) => ignore(Projected(Canvas, Destination)).Return(Next.Done<Projection, Unit>(unit)),
                (true, var elapsed) => Next.Loop<Projection, Unit>(Projected(Canvas, Projection.Interpolate(Start, Destination, MotionEquations.Blend(Motion, elapsed)))),
            };
    }

    private static Projection Projected(Canvas canvas, Projection next) {
        canvas.Projection = next;
        canvas.ScheduleRedraw();
        return canvas.Projection;
    }

    public IO<Named> Save(Canvas canvas, string name, string category = "")
        => (from document in IO.lift(() => Conversions.Required(canvas.Document, subject: name))
            from named in IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(name), RhinoReason.Invalid, name))
            from view in this switch {
                Objects { Query: var query } => IO.lift(() => query.Find(document).Map(static item => item.InstanceId) switch {
                    [] => FinFail<NamedView>(Fault.Of(RhinoReason.Missing, query)),
                    var items => FinSucc(new NamedView(category, name, items)),
                }),
                Named named => IO.lift(() => Find(document, named.Name).Map(view => view.Frame is { } frame
                    ? new NamedView(category, name, frame) : new NamedView(category, name, view.Objects))),
                Region or Current => Bounds(canvas).Map(frame => new NamedView(category, name, frame)),
            }
            from saved in IO.lift(() => Fault.Unless(ReferenceEquals(document, canvas.Document) && document.NamedViews.Add(view), RhinoReason.Declined, name))
            from modified in IO.lift(document.Modify)
            select new Named(view.Name)).OnMainThread;

    public IO<RectangleF> Bounds(Canvas canvas)
        => IO.lift(() => this switch {
            Objects objects => Conversions.Required(canvas.Document, subject: this).Bind(document => objects.Query.Find(document) switch {
                [] => Fault.Of(RhinoReason.Missing, objects.Query),
                var rows => rows.Map(static item => item.Attributes.AggregateBounds).BoundingBox(),
            }),
            Region region => FinSucc(region.Box),
            Named named => Conversions.Required(canvas.Document, subject: this).Bind(document => Find(document, named.Name)
                .Bind(view => Conversions.Present(view.ResolveRectangle(document, out RectangleF frame), frame).ToFin(Fault.Of(RhinoReason.Missing, view)))),
            Current => FinSucc(canvas.VisibleFrame),
        }).Bind(frame => IO.lift(Fault.Unless(Usable(frame), RhinoReason.OutOfRange, frame)).Map(_ => frame)).OnMainThread;

    private static Fin<NamedView> Find(Document document, string name)
        => Optional(document.NamedViews.Views.FirstOrDefault(view => string.Equals(view.Name, name, StringComparison.OrdinalIgnoreCase)))
            .ToFin(Fault.Of(RhinoReason.Missing, name));

    private static bool Usable(RectangleF frame)
        => float.IsFinite(frame.Left) && float.IsFinite(frame.Top) && float.IsFinite(frame.Right) && float.IsFinite(frame.Bottom)
            && frame.Width >= 0f && frame.Height >= 0f;

    internal static bool HasArea(RectangleF frame) => Usable(frame) && frame is { Width: > 0f, Height: > 0f };

    // --- [EDITS]

    public static IO<Unit> Edit<T>(Canvas canvas, RectangleF frame, IDocumentObject owner, T current, Func<T, Seq<DocumentEdit>> edits) where T : notnull
        => Edit(canvas, frame, owner, Garden.Pear(current), next => FinSucc(edits(next.Item)));

    public static IO<Unit> Edit<T>(Canvas canvas, RectangleF frame, IDocumentObject owner, Pear<T> initial, Func<Pear<T>, Fin<Seq<DocumentEdit>>> edits,
        string? constructor = null) where T : notnull
        => (from assistant in IO.lift(static () => Conversions.Required(TypeAssistantServer.Find<T>(), subject: typeof(T).Name))
            from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.Nomen.Name))
            let active = IO.lift(() => Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document.Identity))
            let attached = IO.lift(() => Fault.Unless(ReferenceEquals(document, owner.Document)
                && ReferenceEquals(document.Objects.Find(owner.InstanceId), owner), RhinoReason.Mismatched, owner.InstanceId))
            from matched in active >> attached
            from sized in IO.lift(Fault.Unless(HasArea(frame), RhinoReason.OutOfRange, frame))
            from shown in IO.lift(() => {
                T current = initial.Item;
                Ref<(T Value, Seq<DocumentEdit> Edits, Option<Applied> Preview)> state = Ref((current, Seq<DocumentEdit>(), Option<Applied>.None));
                IO<Option<Applied>> Record(Seq<DocumentEdit> changes)
                    => changes.IsEmpty ? IO.pure(Option<Applied>.None) : DocumentEdit.Apply(document, ("Edit", owner.Nomen.Name), changes)
                        .Map(static applied => Some(applied).Filter(static held => held.Node.IsSome));
                IO<Unit> Withdraw(Option<Applied> preview)
                    => preview.Map(applied => applied.Withdraw.Bind(withdrawn => IO.lift(Fault.Unless(withdrawn, RhinoReason.Mismatched, owner.InstanceId))))
                        .IfNone(unitIO);
                IO<Unit> Change(Pear<T> nextValue)
                    => (from held in state.ValueIO
                        let value = nextValue.Item
                        from present in attached
                        from changes in assistant.Same(current, value) ? IO.pure(Seq<DocumentEdit>()) : IO.lift(() => edits(nextValue).Map(static rows => rows.Strict()))
                        from activeDocument in active
                        from withdrawn in Withdraw(held.Preview)
                        from changed in Record(changes).Try().runFin.As()
                        from restored in (changed.IsFail && held.Preview.IsSome ? Record(held.Edits) : IO.pure(held.Preview)).Try().runFin.As()
                        let next = changed.Match(
                            Succ: preview => (value, changes, preview),
                            Fail: _ => restored.Match(Succ: preview => (held.Value, held.Edits, preview), Fail: _ => (current, Seq<DocumentEdit>(), Option<Applied>.None)))
                        from kept in state.SwapIO(_ => next)
                        from result in IO.lift((changed, restored).Apply(static (_, _) => unit).As())
                        select unit).Uninterrupted;
                IResult Accept(string text)
                    => Session.Run(
                        from present in active >> attached
                        from parsed in IO.lift(() => ParameterValue.Parse(assistant, text, initial, constructor))
                        from updated in when(!assistant.Same(parsed.Item, state.Value.Value), Change(parsed)).As()
                        select Result<T>.Succeed(parsed.Item, text)).IfFail(error => Result<T>.Fail(error is Fault<RhinoReason> fault
                            ? fault.Inner.IfNone(error).Message : error.Message, text));
                canvas.ShowInlineEditor(frame, assistant.Format(current), Accept,
                    () => ignore(Session.Run(state.ValueIO.Bind(held => Withdraw(held.Preview)))));
            })
            select unit).OnMainThread;
}

public sealed record CanvasCapture(Size Size) {
    public Option<CanvasView> View { get; init; }
    public bool Background { get; init; } = true;
    public bool Wires { get; init; } = true;
    public bool Messages { get; init; } = true;

    public IO<Bitmap> Of(Canvas canvas)
        => (from sized in IO.lift(() => Fault.Unless(Size is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, Size))
            from document in IO.lift(() => Conversions.Required(canvas.Document, subject: this))
            from frame in View.IfNone(static () => new CanvasView.Current()).Bounds(canvas)
            from visible in IO.lift(Fault.Unless(CanvasView.HasArea(frame), RhinoReason.OutOfRange, frame))
            from present in IO.lift(Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document.Identity))
            from bitmap in IO.lift(() => Optional(canvas.DrawToBitmap(frame, Size.Width, Size.Height, Background, Wires, Messages))
                .ToFin(Fault.Of(RhinoReason.Unfinished, this)))
            select bitmap).OnMainThread;
}
