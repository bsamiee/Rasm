using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Pad<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlKind Kind { get; init; } = ControlKind.Pad;
    public Seq<View> Behind { get; init; }
    public Option<double> Neutral { get; init; }
    public Option<Seq<Vector2>> Detents { get; init; }
    public Option<(Factor Along, Factor Up)> Lattice { get; init; }
    public Option<string> SpokenValue { get; init; }

    public override View Build(BuildContext context) {
        QuantityFormat format = Value.Formatted(context.Format);
        Seq<View> ground = new Mark(new Figure.Region()) { Style = StyleRole.Well }.Cons(Behind);
        View shown = Value switch {
            Bound<UnitPoint> point when Kind == ControlKind.Sphere => Draw(point, Grips.Point.Through(identity, PlotPlane.Polar.Unit.Constrained), PlotPlane.Polar.Unit, [Vector2.Zero]),
            Bound<UnitPoint> point => Draw(point, Grips.Point, PlotPlane.Cartesian.Unit, [UnitPoint.Center.Vector]),
            Bound<UnitLine> line => Draw(line, Grips.Line, PlotPlane.Cartesian.Unit, []),
            Bound<UnitRect> rect => Draw(rect, Grips.Rect(None), PlotPlane.Cartesian.Unit, []),
            _ => Value.Measured(context.Format).Match(Some: held => Numeric(held with { Fine = context.Style<DragStyle>().Fine, Neutral = Neutral }), None: () => new Readout<T>(Value).Build(context)),
        };
        return (shown with {
            Width = Sizing.Fill,
            Accessibility = shown.Accessibility with {
                Role = Value.Settable ? AccessibilityRole.Group : AccessibilityRole.Status,
                Value = SpokenValue || shown.Accessibility.Value || Value.Value.Map(value => Value.Domain.Written(format, value)),
            },
        }).Showing(Value);

        View Draw<TValue>(Bound<TValue> bound, Grips<TValue> grips, PlotPlane plane, Seq<Vector2> detents, Option<string> reading = default) where TValue : notnull {
            Grips<TValue> snapped = Lattice.Map(step => grips.OnLattice((float)step.Along, (float)step.Up)).IfNone(() => plane switch {
                PlotPlane.Polar when bound is Bound<UnitPoint> => grips.OnLattice(24f),
                PlotPlane.Polar => grips.OnLattice(24f, 10f),
                PlotPlane.Cartesian or PlotPlane.Track or PlotPlane.Mapped => grips.OnLattice(),
            });
            Interaction.Drag<TValue> drag = new(bound, snapped) { Detents = Detents.IfNone(detents) };
            return (SpokenValue || reading).Map(text => drag.Speaking(_ => Some(text))).IfNone(drag).Drawn(plane, ground) with {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            };
        }

        View Numeric(Measurement<T> measured) {
            View Face() => Kind == ControlKind.Sphere
                ? Draw(Value, Directed(measured.Numbers), PlotPlane.Polar.Unit, Vector2.Zero.Cons(Fraction.Partition(4, periodic: true).Map(static turn => new Vector2(turn, 1f))), measured.Text)
                : Planar(measured, ground) with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit } };
            return new Flex(PhysicalAxis.Vertical, measured.Values.ForAll(static numbers => numbers.Count >= 2) ? [Face(), measured.Entry] : [measured.Entry]) {
                Gap = Gap.Row, Accessibility = new() { Value = measured.Text },
            };
        }
    }

    private View Planar(Measurement<T> measured, Seq<View> ground) {
        Scale scale = measured.Scale;
        Seq<(Fraction Share, StyleRole Role)> marked = measured.Marked;
        Seq<View> guides = from mark in marked
                           from along in toSeq(PhysicalAxis.Items)
                           select (View)new Mark(new ValueTrack.Line(along).Across((float)mark.Share, AxisRange.Unit)) { Style = mark.Role };
        Grips<T> grips = Grips.Of<T>(
            value => {
                Seq<double> numbers = measured.Numbers.Read(value).Strict();
                return Grips.Numbered(toSeq(Range(0, numbers.Count / 2)).Map(pair => new Vector2(scale.Share(numbers[2 * pair]), scale.Share(numbers[2 * pair + 1]))));
            }, Place);
        return new Interaction.Drag<T>(Value, Lattice.Map(step => grips.OnLattice((float)step.Along, (float)step.Up)).IfNone(grips)) {
            Detents = Detents.IfNone(() => (from x in marked from y in marked select new Vector2(x.Share, y.Share)).Distinct().Strict()),
            Face = (key, _) => new Layers {
                Accessibility = (from numbers in measured.Values
                                 from pair in Paired(key, numbers)
                                 select new AccessibilityProperties {
                                     Role = AccessibilityRole.Handle,
                                     Label = EditingViews.Numbered(Value, measured.Format.Culture, pair, numbers.Count / 2),
                                     Value = measured.Format.Write(scale.Notation, numbers.Skip(2 * pair).Take(2)),
                                 }.Describing(Value)).IfNone(AccessibilityProperties.Empty),
            },
        }.Drawn(PlotPlane.Cartesian.Unit, ground + guides);

        static Option<int> Paired(Key key, Seq<double> numbers) => Grips.Index(key).Filter(pair => pair < numbers.Count / 2);

        Option<T> Place(T value, Grip grip, KeyModifiers modifiers)
            => from numbers in Some(measured.Numbers.Read(value).Strict())
               from pair in Paired(grip.Key, numbers)
               from written in measured.Numbers.Written(value, numbers.Map((held, index) => (index - 2 * pair) switch {
                   0 => At(held, grip.At.X, modifiers.StepSize),
                   1 => At(held, grip.At.Y, modifiers.StepSize),
                   _ => held,
               })).ToOption()
               select written;

        double At(double current, float share, StepSize size) => (float)scale.Share(current) == share ? current : measured.At(share, size);
    }

    private static Grips<T> Directed(Numbers<T> numbers)
        => Grips.Of<T>(
            value => numbers.Read(value) is [var x, var y, ..]
                ? Grips.Numbered([new Vector2((float)(double.Atan2Pi(y, x) * 0.5d + 1d) % 1f, (float)double.Min(double.Hypot(x, y), 1d))])
                : [],
            (value, grip, _) => {
                double radius = double.Clamp(grip.At.Y, 0d, 1d);
                (double sin, double cos) = double.SinCosPi(grip.At.X * 2d);
                return numbers.Read(value) switch {
                    [_, _, ..] held => numbers.Written(value, held.Map((coordinate, axis) => axis switch {
                        0 => radius * cos,
                        1 => radius * sin,
                        2 => double.CopySign(double.Sqrt(1d - radius * radius), coordinate),
                        _ => coordinate,
                    })).ToOption(),
                    _ => None,
                };
            });
}
