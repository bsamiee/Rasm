using System.ComponentModel;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rhino;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Asks how far by dragging along a shape, by typing it or by taking what is shown, for sliding edges, an offset or a radius. Slide makes the shapes of a value, or of the one nearest a point")]
public sealed record SlideRequest<TValue, TShape>(
    TValue Start, Property<TValue, double> Amount, Func<TValue, Option<Point3d>, IO<Option<(Seq<TShape> Shapes, TValue Value)>>> Slide)
    : Request<(Seq<TShape> Shapes, TValue Value)> where TValue : notnull where TShape : GeometryBase {
    public PointRequest Point { get; init; } = new();

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<(Seq<TShape> Shapes, TValue Value), IO<T>> answered)
        => new Stages<TValue, T>(Start, value => Staged(prompt.Bind(static answer => Done(answer)), value, answered)) { Properties = static _ => Property.Derived<TValue>() }.Ask(doc);

    private Prompt<StageStep<TValue, T>> Staged<T>(Prompt<StageStep<TValue, T>> prompt, TValue value, Func<(Seq<TShape> Shapes, TValue Value), IO<T>> answered) {
        return Prompt.Of(prompt.Text, Point.Previewed(move => new Widget(new WidgetPart(new Primitive.Built((move.At, value), _ => Slide(value, Some(move.At))
                .Map(static found => found.Map(static made => made.Shapes.Map<GeometryBase>(static shape => shape).Strict()).IfNone([])))))), pick => Taken(value, Some(pick.Point))) with {
            Options = prompt.Options,
            Accepts = prompt.Accepts with {
                Nothing = prompt.Accepts.Nothing || Some(new NothingEntry<StageStep<TValue, T>>(
                    Amount.Read(value).Map(static held => string.Create(LocalText.Culture, $"{held}")), Taken(value, None))),
                Values = prompt.Accepts.Values.Add(AcceptedValue.Of(Amount.Domain(value), typed => IO.lift(Amount.Written(value, typed)).Bind(next => Taken(next, None)))),
            },
            TransparentCommands = prompt.TransparentCommands,
        };

        IO<StageStep<TValue, T>> Taken(TValue held, Option<Point3d> at)
            => Slide(held, at).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Declined, at)))).Bind(answered).Bind(static answer => Done(answer));
    }

    private static IO<StageStep<TValue, T>> Done<T>(T answer) => IO.pure<StageStep<TValue, T>>(new StageStep<TValue, T>.Done(answer));
}
