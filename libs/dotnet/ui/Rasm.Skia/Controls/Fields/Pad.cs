using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Pad<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlKind Kind { get; init; } = ControlKind.Pad;
    public Seq<View> Behind { get; init; }
    public Option<Factor> Fine { get; init; }
    public bool Snaps { get; init; }
    public Option<double> Neutral { get; init; }

    public override View Build(BuildContext context) {
        QuantityFormat format = Value.Formatted(context.Format);
        Seq<View> ground = new Mark(new Figure.Region()) { Style = StyleRole.Well }.Cons(Behind);
        View shown = Value switch {
            Bound<UnitPoint> point => Draw(point, Grips.Point, [UnitPoint.Center.Vector]),
            Bound<UnitLine> line => Draw(line, Grips.Line, []),
            Bound<UnitRect> rect => Draw(rect, Grips.Rect(None), []),
            _ => Value.Measured(context.Format).Match(Some: held => Numeric(held with { Fine = Fine, Neutral = Neutral }), None: () => new Readout<T>(Value).Build(context)),
        };
        return (shown with {
            BoxSizing = shown.BoxSizing with { Width = Sizing.Fill },
            Spoken = shown.Spoken with {
                Role = Value.Settable ? AccessRole.Group : AccessRole.Status,
                Value = shown.Spoken.Value || Value.Value.Map<AccessValue>(value => new AccessValue.Text(Value.Domain.Written(format, value))),
            },
        }).Showing(Value);

        View Draw<TValue>(Bound<TValue> bound, Grips<TValue> grips, Seq<Vector2> detents) where TValue : notnull
            => new Interaction.Drag<TValue>(bound, FieldGrips.Latticed(grips)) { Fine = Fine, Snaps = Snaps, Detents = detents }.Drawn(PlotPlane.Cartesian.Unit, ground) with {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            };

        View Numeric(Measurement<T> measured) {
            Option<AccessValue> spoken = measured.Text.Map<AccessValue>(static text => new AccessValue.Text(text));
            View face = Kind == ControlKind.Sphere ? new Interaction.Drag<T>(Value, FieldGrips.Latticed(Directed(measured.Numbers), new Vector2(24f, 10f))) {
                Fine = Fine,
                Snaps = Snaps,
                Detents = Vector2.Zero.Cons(Fraction.Partition(5).Init.Map(static turn => new Vector2(turn, 1f))),
                Face = (_, _) => new Layers { Spoken = (Accessible.Derived with { Role = AccessRole.Handle, Value = spoken }).Describing(Value) },
            }.Drawn(PlotPlane.Polar.Unit, ground) : Planar(measured, ground);
            return new Flex(PhysicalAxis.Vertical, measured.Values.ForAll(static numbers => numbers.Count >= 2)
                ? Seq(face with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit } }, measured.Entry)
                : Seq(measured.Entry)) { Gap = Gap.Row, Spoken = Accessible.Derived with { Value = spoken } };
        }
    }

    private View Planar(Measurement<T> measured, Seq<View> ground) {
        Scale scale = measured.Scale;
        Seq<(Fraction Share, StyleRole Role)> marked = measured.Marked;
        Seq<View> guides = from mark in marked
                           from along in toSeq(PhysicalAxis.Items)
                           select (View)new Mark(new ValueTrack.Line(along).Across((float)mark.Share, AxisRange.Unit)) { Style = mark.Role };
        Grips<T> grips = FieldGrips.Fixed<T>(
            value => {
                Seq<double> numbers = measured.Numbers.Read(value).Strict();
                return Grips.Numbered(toSeq(Range(0, numbers.Count / 2)).Map(pair => new Vector2(scale.Share(numbers[2 * pair]), scale.Share(numbers[2 * pair + 1]))));
            }, Place);
        return new Interaction.Drag<T>(Value, grips) {
            Fine = Fine,
            Snaps = Snaps,
            Detents = (from x in marked from y in marked select new Vector2(x.Share, y.Share)).Distinct().Strict(),
            Face = (key, _) => new Layers {
                Spoken = (from numbers in measured.Values
                          from pair in Paired(key, numbers)
                          select (Accessible.Derived with {
                              Role = AccessRole.Handle,
                              Label = EditingViews.Numbered(Value, measured.Format.Culture, pair, numbers.Count / 2),
                              Value = new AccessValue.Text(measured.Format.Write(scale.Notation, numbers.Skip(2 * pair).Take(2))),
                          }).Describing(Value)).IfNone(Accessible.Derived),
            },
        }.Drawn(PlotPlane.Cartesian.Unit, ground + guides);

        static Option<int> Paired(Key key, Seq<double> numbers) => FieldGrips.Channel(key).Filter(pair => pair < numbers.Count / 2);

        Option<T> Place(T value, Key key, Vector2 at, StepSize size)
            => from numbers in Some(measured.Numbers.Read(value).Strict())
               from pair in Paired(key, numbers)
               from written in measured.Numbers.Written(value, numbers.Map((held, index) => (index - 2 * pair) switch {
                   0 => At(held, at.X, size),
                   1 => At(held, at.Y, size),
                   _ => held,
               })).ToOption()
               select written;

        double At(double current, float share, StepSize size) => (float)scale.Share(current) == share ? current : measured.At(share, size);
    }

    private static Grips<T> Directed(Numbers<T> numbers)
        => FieldGrips.Fixed<T>(
            value => numbers.Read(value) is [var x, var y, ..]
                ? [new Grip(Grips.Keyed(0), new Vector2((float)(double.Atan2Pi(y, x) * 0.5d + 1d) % 1f, (float)double.Min(double.Hypot(x, y), 1d)))]
                : [],
            (value, key, at, _) => {
                double radius = double.Clamp(at.Y, 0d, 1d);
                (double sin, double cos) = double.SinCosPi(at.X * 2d);
                return numbers.Read(value) switch {
                    [_, _, ..] held when key == Grips.Keyed(0) => numbers.Written(value, held.Map((coordinate, axis) => axis switch {
                        0 => radius * cos,
                        1 => radius * sin,
                        2 => double.CopySign(double.Sqrt(1d - radius * radius), coordinate),
                        _ => coordinate,
                    })).ToOption(),
                    _ => None,
                };
            });
}
