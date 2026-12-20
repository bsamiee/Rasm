using System.Numerics;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Dial<T>(Bound<T> Value) : View.Component where T : notnull {
    public Fraction Sweep { get; init; } = new(0.75f);

    // --- [DRAWING]

    public override View Drawn(Context context)
        => Numbers<T>.Derived.Match(Some: numbers => Turned(numbers, Value.Formatted(context.Format)), None: () => new Reading<T>(Value).Drawn(context));

    private View Turned(Numbers<T> numbers, QuantityFormat format) {
        (Scale scale, Option<Seq<double>> values, Option<(double Low, double High)> mixedRange) = numbers.Values(Value);
        (_, View entry, Option<AccessValue> spoken) = numbers.Entry(Value, scale, format, values, mixedRange);
        bool whole = scale.Curve is ScaleCurve.Periodic;
        Fraction sweep = whole ? Fraction.MaxValue : Sweep;
        float start = Reading.Top + (float)sweep / 2f;
        PlotPlane.Polar plane = whole ? PlotPlane.Polar.Unit : Reading.Turn;
        Option<double> held = values.Bind(static shown => shown.Head);
        View drawn = new Part.Drag<T>(Value, Grips.Fixed(Lens<T, Vector2>.New(
            value => new Vector2(start - (float)sweep * (float)scale.Share(numbers.Read(value).Head.IfNone(scale.Origin)), 1f),
            at => value => (float)sweep > 0f
                ? Adjust(value, _ => scale.Positioned((start - at.X) / (float)sweep, Gear.Normal)).IfNone(value)
                : value)) with {
            Incremented = Some<Func<T, Key, int, Gear, Option<T>>>((value, _, steps, gear) =>
                Adjust(value, number => scale.Nudged(number, steps, gear))),
            Endpoint = Some<Func<T, Key, int, Option<T>>>((value, _, sign) => whole ? None : Adjust(value, _ =>
                sign < 0 ? scale.Limits.Low : scale.Limits.High)),
            Assigned = Some<Func<T, Key, double, Option<T>>>((value, _, number) => scale.Nearest(number).Refusal.IsNone
                ? Adjust(value, _ => number) : None),
        }) {
            Face = (_, _) => new Layers {
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Slider,
                    Label = Value.Name,
                    Help = Value.Help,
                    Value = held.Map(number => (AccessValue)new AccessValue.Ranged(number, scale.Limits.Low, scale.Limits.High) {
                        Description = format.Write(scale.Notation, number),
                    }),
                },
            },
        }.Drawn(plane,
            Seq(Reading.Arc(start, sweep, Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, []))
                .Add(held.Bind(number => Reading.Arc(start, sweep,
                    Fraction.Clamped(float.Min((float)scale.Share(scale.Origin), (float)scale.Share(number))),
                    Fraction.Clamped(float.Max((float)scale.Share(scale.Origin), (float)scale.Share(number))),
                    StyleRole.Span, None, [])))
                .Add(held.Map(number => start - (float)sweep * (float)scale.Share(number)).Map(at => (View)new Mark(new Figure.Path([new Vector2(at, 0f), new Vector2(at, 1f)])) {
                    Style = new(StyleRole.Needle),
                }))
                .Somes().Add(entry));
        return drawn with {
            Key = Value.Key,
            Style = drawn.Style with { States = drawn.Style.States.Union(Value.Marks) },
            BoxSizing = BoxSizing.Content with { Aspect = plane.Aspect },
            Spoken = Accessible.Derived with {
                Role = Value.Settable ? AccessRole.Group : AccessRole.Status,
                Label = Value.Name,
                Help = Value.Refused.Map(static error => error.Message) || Value.Help,
                Value = spoken,
                Validation = Value.Refused.Map(static error => new AccessValidation(Invalid: true) { Message = error.Message }),
            },
        };

        Option<T> Adjust(T value, Func<double, double> change) {
            Seq<double> shown = numbers.Read(value).Strict();
            return from before in shown.Head
                   let candidate = change(before)
                   where double.IsFinite(candidate)
                   from after in numbers.Replaced(value, shown, 0, scale.Nearest(candidate).At).ToOption()
                   select after;
        }
    }
}
