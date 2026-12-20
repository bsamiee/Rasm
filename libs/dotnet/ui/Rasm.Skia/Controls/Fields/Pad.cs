using System.Numerics;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Pad<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlForm Form { get; init; } = ControlForm.Pad;
    public Seq<View> Behind { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Seq<View> ground = Behind.Add(new Mark(new Figure.Region()) { Style = new(StyleRole.Well) });
        View shown = Value switch {
            Bound<UnitPoint> point => new Part.Drag<UnitPoint>(point, Grips.Point).Drawn(PlotPlane.Cartesian.Unit, ground),
            Bound<UnitLine> line => new Part.Drag<UnitLine>(line, Grips.Line).Drawn(PlotPlane.Cartesian.Unit, ground),
            Bound<UnitRect> rect => new Part.Drag<UnitRect>(rect, Grips.Rect(None)).Drawn(PlotPlane.Cartesian.Unit, ground),
            _ => Numbers<T>.Derived.Match(
                Some: numbers => Form == ControlForm.Sphere
                    ? new Part.Drag<T>(Value, Directed(numbers)).Drawn(PlotPlane.Polar.Unit, ground)
                    : new Part.Drag<T>(Value, Paired(numbers, Numbers<T>.Scaled(Value.Domain).Over(Value.Value.Map(numbers.Read).IfNone([]))))
                        .Drawn(PlotPlane.Cartesian.Unit, ground),
                None: () => new Reading<T>(Value).Drawn(context)),
        };
        return shown with {
            Style = shown.Style with { States = shown.Style.States.Union(Value.Marks) },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Slider,
                Label = Value.Name,
                Help = Value.Help,
                Value = Value.Text.Map<AccessValue>(static text => new AccessValue.Text(text)),
            },
        };
    }

    // --- [GRIPS]

    private Grips<T> Paired(Numbers<T> numbers, Scale scale)
        => Grips.Fixed(toSeq(Range(0, Value.Value.Map(value => numbers.Read(value).Count / 2).IfNone(1))).Map(pair => Lens<T, Vector2>.New(
            value => numbers.Read(value).Skip(2 * pair).Map(number => (float)scale.Share(number)) switch {
                [var x, var y, ..] => new Vector2(x, y),
                _ => new Vector2((float)scale.Share(scale.Origin)),
            },
            at => value => numbers.Written(value, numbers.Read(value).Map((held, index) => (index - 2 * pair) switch {
                0 => scale.Moved(scale.Ends.Low, at.X, Gear.Normal),
                1 => scale.Moved(scale.Ends.Low, at.Y, Gear.Normal),
                _ => held,
            })).IfFail(value))));

    private static Grips<T> Directed(Numbers<T> numbers)
        => Grips.Fixed(Lens<T, Vector2>.New(
            value => numbers.Read(value) switch {
                [var x, var y, ..] => new Vector2((float)((double.Atan2(y, x) / double.Tau + 1d) % 1d), (float)double.Min(double.Hypot(x, y), 1d)),
                _ => Vector2.Zero,
            },
            at => value => {
                (double sin, double cos) = double.SinCos(at.X * double.Tau);
                double radius = at.Y;
                return numbers.Read(value) switch {
                    [_, _, ..] held => numbers.Written(value, held.Map((coordinate, axis) => axis switch {
                        0 => radius * cos,
                        1 => radius * sin,
                        2 => double.CopySign(double.Sqrt(double.Max(1d - radius * radius, 0d)), coordinate),
                        _ => coordinate,
                    })).IfFail(value),
                    _ => value,
                };
            }));
}
