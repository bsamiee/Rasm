using Eto.Drawing;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parsing;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI.Animation;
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

    public IO<Unit> Show(Canvas canvas, float margin = 20f)
        => Bounds(canvas).Bind(bounds => IO.lift(() => canvas.Navigate(bounds.AdjustSides(margin), (canvas.MinimumZoom, Math.Max(1f, canvas.Projection.Zoom)), Duration.Normal)));

    internal IO<RectangleF> Bounds(Canvas canvas)
        => from document in IO.lift(() => Conversions.Required(canvas.Document, subject: this))
           from bounds in IO.lift(() => this switch {
               Objects { Query: var query } => Optional(query.Find(document).Map(static item => item.Attributes.AggregateBounds))
                   .Filter(static boxes => !boxes.IsEmpty)
                   .Map(static boxes => boxes.BoundingBox())
                   .ToFin(Fault.Of(RhinoReason.Missing, query)),
               Region { Box: var box } => Fin.Succ(box),
               Named { Name: var name } => toSeq(document.NamedViews.Views)
                   .Find(view => string.Equals(view.Name, name, StringComparison.Ordinal))
                   .Bind(view => view.ResolveRectangle(document, out RectangleF frame) ? Some(frame) : None)
                   .ToFin(Fault.Of(RhinoReason.Missing, name)),
           })
           select bounds;

    // --- [EDITS]

    public static IO<Unit> Edit<T>(Canvas canvas, RectangleF frame, IDocumentObject owner, T current, Func<T, Seq<DocumentEdit>> edits) where T : notnull
        => from assistant in IO.lift(static () => Conversions.Required(TypeAssistantServer.Find<T>(), subject: typeof(T).Name))
           from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.Nomen.Name))
           from last in IO.lift(() => Atom((Value: current, Applied: Option<Applied>.None)))
           from shown in IO.lift(() => canvas.ShowInlineEditor(
               frame,
               assistant.Format(current),
               text => Session.Run(IO.lift(() => assistant.Parse(null, text, Garden.Pear(current))).Bind(parsed => Accepted(document, owner, assistant, last, edits, parsed)))
                   .IfFail(error => Result<T>.Fail(error.Message, text)),
               () => ignore(Session.Run(Withdrawn(document, last)))))
           select unit;

    private static IO<IResult> Accepted<T>(Document document, IDocumentObject owner, ITypeAssistant<T> assistant, Atom<(T Value, Option<Applied> Applied)> last, Func<T, Seq<DocumentEdit>> edits, Result<T> parsed)
        where T : notnull
        => (parsed.Success && !assistant.Same(parsed.Value, last.Value.Value)) switch {
            true =>
                from withdrawn in Withdrawn(document, last)
                from applied in DocumentEdit.Apply(document, ("Edit", owner.Nomen.Name), edits(parsed.Value))
                from kept in last.SwapIO(_ => (parsed.Value, Some(applied)))
                select (IResult)parsed,
            false => IO.pure<IResult>(parsed),
        };

    private static IO<Unit> Withdrawn<T>(Document document, Atom<(T Value, Option<Applied> Applied)> last)
        => last.ValueIO.Bind(held => held.Applied.Traverse(applied => IO.lift(() => document.Undo.Undo()).Bind(_ => applied.Withdraw)).As())
            .Map(static _ => unit);
}

public sealed record CanvasCapture(Size Size) {
    public Option<CanvasView> View { get; init; }
    public bool Background { get; init; } = true;
    public bool Wires { get; init; } = true;
    public bool Messages { get; init; } = true;

    public IO<Bitmap> Of(Canvas canvas)
        => from region in View.Map(view => view.Bounds(canvas)).IfNone(() => IO.pure(RectangleF.Empty))
           from bitmap in IO.lift(() => Optional(canvas.DrawToBitmap(region, Size.Width, Size.Height, Background, Wires, Messages)).ToFin(Fault.Of(RhinoReason.Unfinished, this)))
           select bitmap;
}
