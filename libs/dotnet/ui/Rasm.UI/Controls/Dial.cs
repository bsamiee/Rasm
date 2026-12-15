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
    private static readonly Axis s_radial = new Axis.Linear(AxisRange.Unit);

    public Fraction Sweep { get; init; } = new(0.75f);

    // --- [DRAWING]

    public override View Drawn(Context context) => Numbers<T>.Derived.Match(Some: Turned, None: () => new Reading<T>(Value).Drawn(context));

    private View Turned(Numbers<T> numbers) {
        Scale scale = Numbers<T>.Scaled(Value.Domain);
        bool whole = scale.Curve is ScaleCurve.Periodic;
        Fraction sweep = whole ? Fraction.MaxValue : Sweep;
        float start = Reading.Top + (float)sweep / 2f;
        PlotPlane.Polar plane = new(whole ? new Axis.Periodic(AxisRange.Unit, 0, 0) : new Axis.Linear(AxisRange.Unit), Some(s_radial));
        Option<double> held = Value.Value.Bind(value => numbers.Read(value).Head);
        View drawn = new Part.Drag<T>(Value, Grips.Fixed(Lens<T, Vector2>.New(
            value => new Vector2(start - (float)sweep * (float)scale.Share(numbers.Read(value).Head.IfNone(scale.Origin)), 1f),
            at => value => numbers.Written(value, [scale.Moved(scale.Ends.Low, (start - at.X) / (float)sweep, Gear.Normal)]).IfFail(value))) with {
            Incremented = (value, _, sign) => numbers.Read(value).Head
                .Filter(_ => scale.Step > 0d)
                .Bind(number => numbers.Written(value, [scale.Nudged(number, sign, Gear.Normal)]).ToOption()),
        }).Drawn(plane,
            Seq(Reading.Arc(start, sweep, Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, []))
                .Add(held.Bind(number => Reading.Arc(start, sweep,
                    Fraction.Clamped(float.Min((float)scale.Share(scale.Origin), (float)scale.Share(number))),
                    Fraction.Clamped(float.Max((float)scale.Share(scale.Origin), (float)scale.Share(number))),
                    StyleRole.Span, None, [])))
                .Add(held.Map(number => start - (float)sweep * (float)scale.Share(number)).Map(at => (View)new View.Mark(new Figure.Path([new Vector2(at, 0f), new Vector2(at, 1f)])) {
                    Style = new(StyleRole.Needle),
                }))
                .Somes());
        return drawn with {
            Style = drawn.Style with { States = drawn.Style.States.Union(Reading.Marks(Value)) },
            Sizing = BoxSizing.Content with { Aspect = plane.Aspect },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Slider,
                Label = Value.Name,
                Help = Value.Help,
                Value = held.Map(number => (AccessValue)new AccessValue.Ranged(number, scale.Low, scale.High)),
            },
        };
    }
}
