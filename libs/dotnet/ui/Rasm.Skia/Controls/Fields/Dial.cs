using System.Numerics;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Dial<T>(Bound<T> Value) : View.Component where T : notnull {
    public Fraction Sweep { get; init; } = new(0.75f);
    public Option<Factor> Fine { get; init; }
    public Option<double> Neutral { get; init; }
    public bool Snaps { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context)
        => Numbers<T>.Derived.Match(
            Some: numbers => Turned(new(numbers, Value, Value.Formatted(context.Format), Fine, Neutral)),
            None: () => new Reading<T>(Value).Drawn(context));

    private View Turned(NumericField<T> field) {
        Scale scale = field.Scale;
        bool whole = scale.Curve is ScaleCurve.Periodic;
        Fraction sweep = whole ? Fraction.MaxValue : Sweep;
        float start = Reading.Top + (float)sweep / 2f;
        float anchor = (float)scale.Share(Neutral.IfNone(scale.Origin));
        Option<float> held = field.Values.Bind(static shown => shown.Head).Map(number => (float)scale.Share(number));
        View drawn = field.Drag([0], share => new Vector2(Angle(share), 1f), (at, gear) => field.Ticks.Quantized(ShareOf(at.X), gear), Snaps)
            .Drawn(PlotPlane.Polar.Unit,
                Seq(Reading.Arc(start, sweep, Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, []))
                    .Add(held.Bind(share => Reading.Arc(start, sweep,
                        Fraction.Clamped(float.Min(anchor, share)), Fraction.Clamped(float.Max(anchor, share)), StyleRole.Span, None, [])))
                    .Somes()
                + field.Ticks.Marked.Map(mark => Ray(mark.Share, (float)Fraction.Half, mark.Role))
                + held.Map(share => Ray(share, 0f, StyleRole.Needle)).ToSeq()
                + Seq(field.Entry));
        return Reading.Marked(drawn with {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = PlotPlane.Polar.Unit.Aspect },
            Spoken = Accessible.Derived with {
                Role = Value.Settable ? AccessRole.Group : AccessRole.Status,
                Value = field.Spoken,
            },
        }, Value);

        View Ray(double share, float from, StyleRole role)
            => new Mark(new Figure.Path([new Vector2(Angle(share), from), new Vector2(Angle(share), 1f)])) { Style = new(role) };

        float Angle(double share) {
            double raw = (double)start - (float)sweep * share;
            return (float)(raw - double.Floor(raw));
        }

        double ShareOf(float angle) {
            double turn = (double)start - angle;
            double raw = turn - double.Floor(turn);
            double arc = (float)sweep;
            return whole ? raw : arc is 0d ? double.NaN : raw <= arc ? raw / arc : raw < (arc + 1d) / 2d ? 1d : 0d;
        }
    }
}
