using System.ComponentModel;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rhino;
using Rhino.Input;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Asks how far by dragging along a shape, by typing it or by taking what is shown, for sliding edges, an offset or a radius. Slide makes the shapes of a value, or of the one nearest a point")]
public sealed record SlideRequest<TValue, TShape>(
    TValue Start, Property<TValue, double> Amount, Func<TValue, Option<Point3d>, IO<Option<(Seq<TShape> Shapes, TValue Value)>>> Slide)
    : Request<(Seq<TShape> Shapes, TValue Value)> where TValue : notnull where TShape : GeometryBase {
    public PointRequest Point { get; init; } = new();

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<(Seq<TShape> Shapes, TValue Value), IO<T>> answered)
        => new Stages<TValue, T>(Start, value => Staged(prompt.Bind(static answer => IO.pure(Next.Done<TValue, T>(answer))), value,
            (at, made) => Slide(made, at).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Declined, at)))).Bind(answered).Map(Next.Done<TValue, T>))) {
            Properties = static _ => Property.Derived<TValue>(),
        }.Ask(doc);

    private Prompt<TStep> Staged<TStep>(Prompt<TStep> prompt, TValue value, Func<Option<Point3d>, TValue, IO<TStep>> taken) {
        Prompt<TStep> typed = prompt.Through(Point.Previewed(pick => new Widget(new WidgetPart(new Primitive.Built((pick.Point, value), _ => Slide(value, Some(pick.Point))
                .Map(static found => found.Map(static made => made.Shapes.Map<GeometryBase>(static shape => shape).Strict()).IfNone([])))))), pick => taken(Some(pick.Point), value))
            .OnTyped(Amount.Domain(value), entered => IO.lift(Amount.Written(value, entered)).Bind(next => taken(None, next)));
        return typed.Accepts(GetResult.Nothing) ? typed
            : typed.OnEnter(taken(None, value), Amount.Read(value).Map(static held => string.Create(LocalText.Culture, $"{held}")));
    }
}
