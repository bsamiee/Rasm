using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Dial<T>(Bound<T> Value) : View.Component where T : notnull {
    private const float Top = 0.25f;

    public Fraction Sweep { get; init; } = new(0.75f);

    // --- [DRAWING]

    public override View Drawn(Context context)
        => Numbers<T>.Derived.Match(Some: numbers => Turned(numbers, Numbers<T>.Scaled(Value.Domain)), None: () => new Reading<T>(Value).Drawn(context));

    private View Turned(Numbers<T> numbers, Scale scale) {
        bool whole = scale.Curve is ScaleCurve.Periodic;
        float sweep = whole ? (float)Fraction.MaxValue : (float)Sweep;
        float start = Top + sweep / 2f;
        PlotPlane.Polar plane = new(whole ? new Axis.Periodic(AxisRange.Unit, 0, 0) : new Axis.Linear(AxisRange.Unit), None);
        Option<float> angle = Value.Value.Bind(value => numbers.Read(value).Head).Map(held => start - sweep * (float)scale.Share(held));
        View drawn = new Part.Drag<T>(Value, Grips.Fixed(Lens<T, Vector2>.New(
            value => new Vector2(start - sweep * (float)scale.Share(numbers.Read(value).Head.IfNone(scale.Origin)), 1f),
            at => value => numbers.Written(value, [scale.Moved(scale.Ends.Low, (start - at.X) / sweep - (whole ? float.Floor((start - at.X) / sweep) : 0f), Gear.Normal)]).IfFail(value)))).Drawn(plane,
            Seq(AxisRange.Validated(start - sweep, start).ToOption().Map(span => (View)new View.Mark(new Figure.Region { First = span }) { Style = new(StyleRole.Track) }))
                .Add(angle.Map(at => (View)new View.Mark(new Figure.Path([new Vector2(at, 0f), new Vector2(at, 1f)])) { Style = new(StyleRole.Needle) }))
                .Somes());
        return drawn with {
            Style = drawn.Style with { States = drawn.Style.States.Union(Reading.Marks(Value)) },
            Sizing = BoxSizing.Content with { Aspect = plane.Aspect },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Slider,
                Label = Value.Name,
                Help = Value.Help,
                Value = Value.Value.Bind(value => numbers.Read(value).Head).Map(held => (AccessValue)new AccessValue.Ranged(held, scale.Low, scale.High)),
            },
        };
    }
}
