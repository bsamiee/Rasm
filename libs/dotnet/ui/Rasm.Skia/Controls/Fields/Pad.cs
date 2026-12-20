using System.Numerics;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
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
    public Option<Factor> Fine { get; init; }
    public bool Snaps { get; init; }
    public Option<double> Neutral { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        QuantityFormat format = Value.Formatted(context.Format);
        Seq<View> ground = new Mark(new Figure.Region()) { Style = new(StyleRole.Well) }.Cons(Behind);
        View shown = Value switch {
            Bound<UnitPoint> point => Draw(point, Grips.Point, [UnitPoint.Center.Vector]),
            Bound<UnitLine> line => Draw(line, Grips.Line, []),
            Bound<UnitRect> rect => Draw(rect, Grips.Rect(None), []),
            _ => Numbers<T>.Derived.Match(Some: Numeric, None: () => new Reading<T>(Value).Drawn(context)),
        };
        return Reading.Marked(shown with {
            BoxSizing = shown.BoxSizing with { Width = Sizing.Fill },
            Spoken = shown.Spoken with {
                Role = Value.Settable ? AccessRole.Group : AccessRole.Status,
                Value = shown.Spoken.Value || Value.Value.Map<AccessValue>(value => new AccessValue.Text(Value.Domain.Written(format, value))),
            },
        }, Value);

        View Draw<TValue>(Bound<TValue> bound, Grips<TValue> grips, Seq<Vector2> detents) where TValue : notnull
            => new Part.Drag<TValue>(bound, FieldGrips.Geared(grips)) { Fine = Fine, Snaps = Snaps, Detents = detents }.Drawn(PlotPlane.Cartesian.Unit, ground) with {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            };

        View Numeric(Numbers<T> numbers) {
            NumericField<T> field = new(numbers, Value, format, Fine, Neutral);
            View entry = field.Entry;
            View face = Form == ControlForm.Sphere ? new Part.Drag<T>(Value, FieldGrips.Geared(Directed(numbers), new Vector2(24f, 10f))) {
                Fine = Fine,
                Snaps = Snaps,
                Detents = Vector2.Zero.Cons(Fraction.Partition(5).Init.Map(static turn => new Vector2(turn, 1f))),
                Face = (_, _) => new Layers { Spoken = Reading.Described(Value, Accessible.Derived with { Role = AccessRole.Handle, Value = field.Spoken }) },
            }.Drawn(PlotPlane.Polar.Unit, ground) : Planar(field, ground);
            return new Flex(PhysicalAxis.Vertical, field.Values.ForAll(static rows => rows.Count >= 2)
                ? Seq(face with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit } }, entry)
                : Seq(entry)) { Gap = Gap.Row, Spoken = Accessible.Derived with { Value = field.Spoken } };
        }
    }

    private View Planar(NumericField<T> field, Seq<View> ground) {
        Numbers<T> numbers = field.Numbers;
        Scale scale = field.Scale;
        Seq<(float Share, StyleRole Role)> marked = field.Ticks.Marked;
        Seq<View> guides = from mark in marked
                           from along in toSeq(PhysicalAxis.Items)
                           select (View)new Mark(new Figure.Path([along.With(Vector2.Zero, mark.Share), along.With(Vector2.One, mark.Share)])) { Style = new(mark.Role) };
        Grips<T> grips = FieldGrips.Fixed<T>(
            value => {
                Seq<double> shown = numbers.Read(value).Strict();
                return Grips.Numbered(toSeq(Range(0, shown.Count / 2)).Map(pair =>
                    new Vector2((float)scale.Share(shown[2 * pair]), (float)scale.Share(shown[2 * pair + 1]))));
            }, Place);
        return new Part.Drag<T>(Value, grips) {
            Fine = Fine,
            Snaps = Snaps,
            Detents = (from x in marked from y in marked select new Vector2(x.Share, y.Share)).Distinct().Strict(),
            Face = (key, _) => new Layers {
                Spoken = (from shown in field.Values
                          from pair in Paired(key, shown)
                          select Reading.Described(Value, Accessible.Derived with {
                              Role = AccessRole.Handle,
                              Label = Reading.Component(Value, field.Format, pair, shown.Count / 2),
                              Value = new AccessValue.Text(field.Format.Write(scale.Notation, shown.Skip(2 * pair).Take(2))),
                          })).IfNone(Accessible.Derived),
            },
        }.Drawn(PlotPlane.Cartesian.Unit, ground + guides);

        static Option<int> Paired(Key key, Seq<double> shown) => FieldGrips.Channel(key).Filter(pair => pair < shown.Count / 2);

        Option<T> Place(T value, Key key, Vector2 at, Gear gear)
            => from shown in Some(numbers.Read(value).Strict())
               from pair in Paired(key, shown)
               from written in numbers.Written(value, shown.Map((held, index) => (index - 2 * pair) switch {
                   0 => At(held, at.X, gear),
                   1 => At(held, at.Y, gear),
                   _ => held,
               })).ToOption()
               select written;

        double At(double current, float share, Gear gear)
            => (float)scale.Share(current) == share ? current : field.Ticks.Quantized(share, gear);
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
