using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Pad<T>(Bound<T> Value) : View.Component where T : notnull {
    private static readonly PlotPlane.Polar s_sphere = new(new Axis.Periodic(AxisRange.Unit, 0, 0), Some<Axis>(new Axis.Linear(AxisRange.Unit)));

    public ControlForm Form { get; init; } = ControlForm.Pad;
    public Seq<View> Behind { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        View shown = Value switch {
            Bound<UnitPoint> point => Planar(new Part.Drag<UnitPoint>(point, Grips.Point)),
            Bound<UnitLine> line => Planar(new Part.Drag<UnitLine>(line, Grips.Line)),
            Bound<UnitRect> rect => Planar(new Part.Drag<UnitRect>(rect, Grips.Rect(None))),
            _ => Numbers<T>.Derived.Match(
                Some: numbers => Form == ControlForm.Sphere ? Sphere(numbers) : Paired(numbers, Numbers<T>.Scaled(Value.Domain)),
                None: () => new Reading<T>(Value).Drawn(context)),
        };
        return shown with {
            Style = shown.Style with { States = shown.Style.States.Union(Reading.Marks(Value)) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            Spoken = Accessible.Derived with { Role = AccessRole.Slider, Label = Value.Name, Help = Value.Help, Value = Some<AccessValue>(new AccessValue.Text(Value.Text)) },
        };
    }

    private View Planar<TValue>(Part.Drag<TValue> drag) where TValue : notnull
        => drag.Drawn(PlotPlane.Cartesian.Unit, Behind.Add(new View.Mark(new Figure.Region()) { Style = new(StyleRole.Well) }));

    private View Paired(Numbers<T> numbers, Scale scale)
        => new Part.Drag<T>(Value, Grips.Fixed(toSeq(Range(0, Value.Value.Map(value => numbers.Read(value).Count / 2).IfNone(1))).Map(pair => Lens<T, Vector2>.New(
            value => Placed(numbers.Read(value), pair, scale),
            at => value => numbers.Written(value, numbers.Read(value).Map((held, index) => (index - 2 * pair) switch {
                0 => scale.Moved(scale.Ends.Low, at.X, Gear.Normal),
                1 => scale.Moved(scale.Ends.Low, at.Y, Gear.Normal),
                _ => held,
            })).IfFail(value))))).Drawn(PlotPlane.Cartesian.Unit, Behind.Add(new View.Mark(new Figure.Region()) { Style = new(StyleRole.Well) }));

    private View Sphere(Numbers<T> numbers)
        => new Part.Drag<T>(Value, Grips.Fixed(Lens<T, Vector2>.New(
            value => numbers.Read(value) switch {
                [var x, var y, ..] => new Vector2((float)((double.Atan2(y, x) / double.Tau + 1d) % 1d), (float)double.Min(double.Hypot(x, y), 1d)),
                _ => Vector2.Zero,
            },
            at => value => numbers.Read(value) switch {
                [_, _, var z, ..] held => numbers.Written(value, held.Map((axis, index) => index switch {
                    0 => at.Y * double.Cos(at.X * double.Tau),
                    1 => at.Y * double.Sin(at.X * double.Tau),
                    2 => double.CopySign(double.Sqrt(double.Max(1d - double.Pow(at.Y, 2d), 0d)), z),
                    _ => axis,
                })).IfFail(value),
                _ => value,
            }))).Drawn(s_sphere, Behind.Add(new View.Mark(new Figure.Region()) { Style = new(StyleRole.Well) }));

    private static Vector2 Placed(Seq<double> held, int pair, Scale scale)
        => new((float)scale.Share(held.At(2 * pair).IfNone(scale.Origin)), (float)scale.Share(held.At((2 * pair) + 1).IfNone(scale.Origin)));
}
