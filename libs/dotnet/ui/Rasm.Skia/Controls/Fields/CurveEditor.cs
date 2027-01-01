using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CurveEditor(Bound<Response<double>> Value) : View.Component {
    public ControlKind Kind { get; init; } = ControlKind.Bar;
    public Scale Along { get; init; } = Scale.Percent;
    public Scale Up { get; init; } = Scale.Percent;
    public Option<string> AlongName { get; init; }
    public Option<string> UpName { get; init; }
    public Option<EmpiricalDistribution> Distribution { get; init; }
    public int Bins { get; init => field = int.Max(1, value); } = 64;
    public int Probes { get => field > 0 ? field : int.CreateSaturating(4L * Bins); init; }
    public Func<Fraction, bool> Active { get; init; } = static share => share > 1e-3f;
    public Seq<ResponseBlend> Blends { get; init; } = ResponseBlend.Of<double>();
    public PlotPlane.Cartesian Plane { get; init; } = PlotPlane.Cartesian.Unit;
    public Func<Response<double>, Func<double, double>> Fit { get; init; } = static response => at => response.At(at).IfNone(double.NaN);
    public Seq<Func<double, double>> References { get; init; }
    public Seq<View> Behind { get; init; }
    public Seq<View> Tools { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }

    public CurveEditor(Bound<ResponseCurve> curve) : this(curve.Focused(static held => Some(held.Response), static (_, next) => ResponseCurve.Of(next))) { }

    public override View Build(BuildContext context) {
        QuantityFormat format = Value.Formatted(context.Format);
        Seq<Knot<double>> knots = Value.Value.Map(static held => held.Knots).IfNone([]);
        Scale along = Spanned(Along, knots.Map(static knot => knot.At) + Distribution.ToSeq().Bind(static held => Seq(held.Least, held.Most)));
        Scale up = Spanned(Up, knots.Map(static knot => knot.Value));
        Option<(Response<double> Held, Func<double, double> Level, Mark Mark)> graph =
            from held in Value.Value let level = Fit(held) select (held, level, Graphed(level, along, up, new(StyleRole.Series) { Series = Style.Series }));
        View drawn = Kind == ControlKind.Pad
            ? Editor()
            : new Opening(graph.Map<View>(curve => new Plotted(Plane, curve.Mark) {
                Style = new(StyleRole.Field) { States = Value.States },
            }).IfNone(Bound.Blank), Editor);
        return (drawn with { BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill } }).Showing(Value);

        View Editor() => graph.Map(curve => Edited(curve.Held, curve.Mark, curve.Level)).IfNone(Bound.Blank);

        View Edited(Response<double> held, Mark mark, Func<double, double> read) {
            View canvas = new Interaction.Drag<Response<double>>(Value, Grips.Curve(along, up).OnLattice().Through(Projected, Unprojected)) {
                Chosen = Chosen,
            }.Speaking(key => held.Knots.At(key).Map(knot => format.Listed([format.Write(along.Notation, knot.At), format.Write(up.Notation, knot.Value)]))).Drawn(Plane, Behind
                + Distribution.Bind(spread => Spread(spread, along)).ToSeq()
                + toSeq(PhysicalAxis.Items).Map<View>(static axis => new Mark(new Figure.Grid(axis)) { Style = StyleRole.Grid })
                + (Along == Up ? Seq<View>(new Mark(new Figure.Path([Projected(Vector2.Zero), Projected(Vector2.One)])) { Style = StyleRole.GridFine }) : [])
                + References.Map<View>(reference => Graphed(reference, along, up, StyleRole.Trace))
                + Seq<View>(mark)
                + Distribution.ToSeq().Map<View>(spread => new Plotted(Plane, held.Knots.Map(knot => Affecting(knot, spread, format, along, up))))) with {
                Style = new(StyleRole.Well) { States = Value.States },
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
                Accessibility = new() { Role = AccessibilityRole.Group },
            };
            return Value.Settable
                ? new Flex(PhysicalAxis.Vertical, canvas, Tooled(held, format, value => up.Share(read(value))), Listed(held, format, along, up)) { Gap = Gap.Row, Width = Sizing.Fill }
                : canvas;
        }
    }

    // --- [GRAPH]

    private static Scale Spanned(Scale scale, Seq<double> values)
        => (scale with {
            Usual = scale.Usual.Map(usual => values.Filter(double.IsFinite).Fold(usual, static (held, value) => (double.Min(held.Low, value), double.Max(held.High, value)))),
        }).Over(values);

    private Vector2 Projected(Vector2 share) => new(Plane.X.Value(share.X), Plane.Y.Value(share.Y));
    private Vector2 Unprojected(Vector2 at) => new(Plane.X.Fraction(at.X), Plane.Y.Fraction(at.Y));

    private Mark Graphed(Func<double, double> level, Scale along, Scale up, ElementStyle style)
        => new(new Figure.Curve(Plane.X.Domain, input => Plane.Y.Value(up.Share(level(along.AtShare(Plane.X.Fraction(input))))))) { Style = style };

    // --- [DISTRIBUTION]

    private Option<View> Spread(EmpiricalDistribution spread, Scale along) {
        Seq<double> below = spread.ShareBelow(double.BitDecrement(along.Ends.Low))
            .Cons(toSeq(Range(1, Bins)).Map(edge => spread.ShareBelow(along.AtShare((double)edge / Bins)))).Strict();
        Seq<double> shares = below.Zip(below.Tail, static (low, high) => double.Abs(high - low)).Strict();
        double most = shares.Max(0d);
        return (most > 0d ? Bins is 1 ? Some<Figure>(new Figure.Region())
            : AxisRange.Validated(Plane.X.Value(0.5f / Bins), Plane.X.Value(1f - 0.5f / Bins)).ToOption()
                .Map<Figure>(centers => new Figure.Bars(centers, Samples.Of(shares.Map(share => Plane.Y.Value((float)(share / most))))) { Floor = Plane.Y.Domain.From })
            : None).Map<View>(figure => new Mark(figure) { Style = StyleRole.Trace });
    }

    private Positioned Affecting(Knot<double> knot, EmpiricalDistribution spread, QuantityFormat format, Scale along, Scale up) {
        Vector2 at = new(along.Share(knot.At), up.Share(knot.Value));
        return new(Projected(at), new Text(format.Write(Scale.Percent.Notation, 1d - spread.ShareBelow(knot.At))) { Role = TypeRole.Note, MaxLines = 1, Style = StyleRole.OverlayCaption }) {
            Align = UnitPoint.Clamped(at with { Y = at.Y < 0.5f ? 1f : 0f }),
        };
    }

    // --- [TOOLS]

    private Flex Tooled(Response<double> held, QuantityFormat format, Func<double, Fraction> level)
        => new(PhysicalAxis.Horizontal, Seq<View>(Value.Blending(Blends, format.Culture)) + Tools
            + (from spread in Distribution
               where held.Measure == ResponseMeasure.Value && spread.Least < spread.Most
                   && held.Knots is [{ At: var first }, .., { At: var last }] && (first, last) != (spread.Least, spread.Most)
               let label = Readout.Words.Write(format.Culture, "Curve.Fit")
               select (View)(Buttons.Pressable([new Text(label) { Role = TypeRole.Label, MaxLines = 1 }],
                   Some<Interaction>(new Interaction.Press(_ => Value.Edited(new Edit<Response<double>>(EditPhase.Commit, response => response.Fitted(spread.Least, spread.Most))))),
                   new AccessibilityProperties { Label = label }) with { Key = new Key.Named(nameof(Response<>.Fitted)).Under(Value.Key) })).ToSeq()
            + (from spread in Distribution
               let probes = Probes
               let share = (double)Enumerable.Range(0, probes).Count(probe => Active(level(spread.ValueAt((probe + 0.5d) / probes)))) / probes
               select (View)new Text(Readout.Words.Write(format.Culture, "Curve.Acts", ("share", format.Write(Scale.Percent.Notation, share)))) {
                   Role = TypeRole.Note, MaxLines = 1, Style = StyleRole.Caption,
               }).ToSeq()) { Gap = Gap.Row, Align = UnitPoint.Center, Wraps = true, Width = Sizing.Fill };

    private Grid Listed(Response<double> held, QuantityFormat format, Scale along, Scale up) {
        string placed = AlongName.IfNone(() => Readout.Words.Write(format.Culture, "Curve.Input"));
        string level = UpName.IfNone(() => Readout.Words.Write(format.Culture, "Curve.Output"));
        Option<EmpiricalDistribution> shared = Distribution.Filter(_ => held.Measure == ResponseMeasure.Value);
        return new Grid(new Tracks(toSeq(Enumerable.Repeat(Sizing.Fill, shared.IsSome ? 3 : 2))), held.Knots.Map((_, index) => {
            Scale between = along.Within(index > 0 ? held.Knots[index - 1].At : along.Low.At, index + 1 < held.Knots.Count ? held.Knots[index + 1].At : along.High.At);
            return Seq<View>(Typed(index, nameof(Knot<>.At), placed, between, static knot => knot.At, static (knot, at) => knot with { At = at }))
                + shared.Map<View>(spread => Typed(index, nameof(EmpiricalDistribution.ShareBelow), Readout.Words.Write(format.Culture, "Curve.Affects"), Scale.Percent,
                    knot => 1d - spread.ShareBelow(knot.At), (knot, share) => knot with { At = spread.ValueAt(1d - share) })).ToSeq()
                + Seq<View>(Typed(index, nameof(Knot<>.Value), level, up, static knot => knot.Value, static (knot, value) => knot with { Value = value }));
        })) { Width = Sizing.Fill };
    }

    private Slider<double> Typed(int index, string member, string name, Scale scale, Func<Knot<double>, double> read, Func<Knot<double>, double, Knot<double>> write)
        => new(Value.Focused(response => response.Knots.At(index).Map(read),
            (response, number) => response with { Knots = response.Knots.Map((knot, at) => at == index ? write(knot, number) : knot) },
            new Domain<double>.Measured(scale)) with { Key = new Key.Named(member).Under(Grips.Keyed(index)).Under(Value.Key), Name = name }) { Kind = ControlKind.Scrub };
}
