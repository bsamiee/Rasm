using Eto.Drawing;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parsing;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI.Canvas;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public closed record CanvasView {

    // --- [CASES]

    public sealed record Objects(ObjectQuery Query) : CanvasView;

    public sealed record Region(RectangleF Box) : CanvasView;

    public sealed record Named(string Name) : CanvasView;

    // --- [VIEWING]

    public IO<Unit> Show(Canvas canvas, float margin = 20f, Option<(float Min, float Max)> zoom = default, Option<TimeSpan> duration = default)
        => Bounds(canvas).Bind(bounds => IO.lift(() => {
            RectangleF frame = bounds.AdjustSides(margin);
            (float min, float max) limits = zoom.IfNone(() => (canvas.MinimumZoom, float.Max(1f, canvas.Projection.Zoom)));
            duration.Match(Some: time => canvas.Navigate(frame, limits, time), None: () => canvas.Navigate(frame, limits));
        }));

    internal IO<RectangleF> Bounds(Canvas canvas)
        => IO.lift(() => Conversions.Required(canvas.Document, subject: this).Bind<RectangleF>(document => this switch {
            Objects objects => objects.Query.Find(document) switch {
                [] => Fault.Of(RhinoReason.Missing, objects.Query),
                var rows => rows.Map(static item => item.Attributes.AggregateBounds).BoundingBox(),
            },
            Region region => region.Box,
            Named named => Optional(document.NamedViews.Views.FirstOrDefault(view => string.Equals(view.Name, named.Name, StringComparison.OrdinalIgnoreCase)))
                .ToFin(Fault.Of(RhinoReason.Missing, named.Name))
                .Bind(view => Conversions.Present(view.ResolveRectangle(document, out RectangleF frame), frame).ToFin(Fault.Of(RhinoReason.Missing, view))),
        }));

    // --- [EDITS]

    public static IO<Unit> Edit<T>(Canvas canvas, RectangleF frame, IDocumentObject owner, T current, Func<T, Seq<DocumentEdit>> edits) where T : notnull
        => from assistant in IO.lift(static () => Conversions.Required(TypeAssistantServer.Find<T>(), subject: typeof(T).Name))
           from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.Nomen.Name))
           from matched in IO.lift(Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document.Identity))
           from shown in IO.lift(() => {
               (T Value, Option<Applied> Applied, T Beneath) last = (current, None, current);
               Pear<T> initial = Garden.Pear(current);
               IO<Applied> Apply(T value) => IO.lift(() => edits(value)).Bind(changes => DocumentEdit.Apply(document, ("Edit", owner.Nomen.Name), changes));
               IO<Unit> Change(T value) =>
                   from attached in IO.lift(() => Fault.Unless(ReferenceEquals(document, owner.Document), RhinoReason.Mismatched, owner.InstanceId))
                   let held = last
                   from withdrawn in held.Applied.Map(static applied => applied.Withdraw).IfNone(IO.pure(value: false))
                   let prior = withdrawn ? held.Beneath : held.Value
                   from reset in when(withdrawn, IO.lift(() => last = (prior, None, prior)).Map(unit)).As()
                   from applied in (assistant.Same(prior, value)
                       ? IO.pure(Option<Applied>.None)
                       : Apply(value).Map(static record => Some(record))
                           .Catch(IO<Option<Applied>> (Error error) => when(withdrawn, Apply(held.Value)
                               .Bind(restored => IO.lift(() => last = (held.Value, Some(restored), prior))).Map(unit)).As()
                               .MapFail(failed => Error.Many(error, failed))
                               .Bind(_ => IO.fail<Option<Applied>>(error))).As())
                   from kept in IO.lift(() => last = (value, applied, prior))
                   select unit;
               IResult Accept(string text)
                   => Session.Run(
                       from active in IO.lift(() => Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document.Identity))
                       from parsed in IO.lift(() => assistant.Parse(null, text, initial))
                       from updated in (parsed.Success && !assistant.Same(parsed.Value, last.Value) ? Change(parsed.Value) : unitIO)
                       select parsed).IfFail(error => Result<T>.Fail(error.Message, text));
               canvas.ShowInlineEditor(frame, assistant.Format(current), Accept, () => ignore(Session.Run(Change(current))));
           })
           select unit;
}

public sealed record CanvasCapture(Size Size) {
    public Option<CanvasView> View { get; init; }
    public bool Background { get; init; } = true;
    public bool Wires { get; init; } = true;
    public bool Messages { get; init; } = true;

    public IO<Bitmap> Of(Canvas canvas)
        => from sized in IO.lift(() => Fault.Unless(Size is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, Size))
           from region in View.Traverse(view => view.Bounds(canvas)).As()
           from bitmap in IO.lift(() => Optional(canvas.DrawToBitmap(region.IfNone(RectangleF.Empty), Size.Width, Size.Height, Background, Wires, Messages))
               .ToFin(Fault.Of(RhinoReason.Unfinished, this)))
           select bitmap;
}
