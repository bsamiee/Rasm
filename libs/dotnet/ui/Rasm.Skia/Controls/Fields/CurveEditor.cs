using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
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
    public Option<IDistribution> Distribution { get; init; }
    public int Bins { get; init; } = 64;
    public Seq<ResponseBlend> Blends { get; init; } = Response<double>.Blends;
    public PlotPlane.Cartesian Plane { get; init; } = PlotPlane.Cartesian.Unit;
    public Func<Response<double>, Func<double, double>> Fit { get; init; } = static response => at => response.At(at).IfNone(double.NaN);
    public Seq<Func<double, double>> References { get; init; }
    public Option<Samples> Underlay { get; init; }
    public Seq<View> Behind { get; init; }
    public Seq<View> Tools { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Factor> Fine { get; init; }
    public bool Snaps { get; init; }

    public CurveEditor(Bound<ResponseCurve> curve) : this(curve.Focused(static held => Some(held.Response), static (_, next) => ResponseCurve.Of(next))) { }

    public override View Drawn(Context context) {
        QuantityFormat format = Value.Formatted(context.Format);
        Seq<Knot<double>> knots = Value.Value.Map(static held => held.Knots).IfNone([]);
        Scale along = Spanned(Along, knots.Map(static knot => knot.At) + Distribution.ToSeq().Bind(static held => Seq(held.Least, held.Most)));
        Scale up = Spanned(Up, knots.Map(static knot => knot.Value));
        Option<Mark> graph = Value.Value.Map(held => Graphed(Fit(held), along, up, new(StyleRole.Series) { Series = Style.Series }));
        View drawn = Kind == ControlKind.Pad
            ? Editor()
            : new Opening(graph.Map<View>(mark => new Plotted(Plane, new Pinned(Plane.Center, mark)) {
                Style = new(StyleRole.Field) { States = Value.States },
            }).IfNone(Bound.Blank), new Lazy<View>(Editor));
        return (drawn with { BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill } }).Showing(Value);

        View Editor() => Value.Value.Bind(held => graph.Map(mark => Edited(held, mark))).IfNone(Bound.Blank);

        View Edited(Response<double> held, Mark mark) {
            View canvas = new Interaction.Drag<Response<double>>(Value, Placed(along, up)) {
                Chosen = Chosen,
                Fine = Fine,
                Snaps = Snaps,
                Face = (key, _) => new Layers {
                    Spoken = (Accessible.Derived with {
                        Role = AccessRole.Handle,
                        Value = held.Knots.At(key).Map<AccessValue>(knot => new AccessValue.Text(
                            format.Culture.TextInfo.Listed([format.Write(along.Notation, knot.At), format.Write(up.Notation, knot.Value)]))),
                    }).Describing(Value),
                },
            }.Drawn(Plane, Behind
                + Underlay.Map<View>(underlay => new Mark(new Figure.Curve(Plane.X.Domain, underlay) { Fill = new Floor.Baseline(Plane.Y.Domain.From) }) { Style = StyleRole.Trace }).ToSeq()
                + Distribution.Bind(spread => Spread(spread, along)).ToSeq()
                + toSeq(PhysicalAxis.Items).Map<View>(static axis => new Mark(new Figure.Grid(axis)) { Style = StyleRole.Grid })
                + (Along == Up ? Seq<View>(new Mark(new Figure.Path([Projected(Vector2.Zero), Projected(Vector2.One)])) { Style = StyleRole.GridFine }) : [])
                + References.Map<View>(reference => Graphed(reference, along, up, StyleRole.Trace))
                + Seq<View>(mark)
                + Distribution.ToSeq().Map<View>(spread => new Plotted(Plane, held.Knots.Map(knot => Affecting(knot, spread, format, along, up))))) with {
                Style = new(StyleRole.Well) { States = Value.States },
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
                Spoken = Accessible.Derived with { Role = AccessRole.Group },
            };
            return Value.Settable
                ? new Flex(PhysicalAxis.Vertical, canvas, Tooled(held, format, up), Listed(held, format, along, up)) { Gap = Gap.Row, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } }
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
        => new(new Figure.Graph(Plane.X.Domain, input => Plane.Y.Value(up.Share(level(along.AtShare(Plane.X.Fraction(input))))))) { Style = style };

    private Grips<Response<double>> Placed(Scale along, Scale up) {
        Grips<Response<double>> unit = FieldGrips.Latticed(Grips.Curve(along, up));
        return unit with {
            Read = response => unit.Read(response).Map(grip => grip with { At = Projected(grip.At) }),
            Moved = (response, targets, modifiers) => unit.Moved(response, targets.Map(grip => grip with { At = Unprojected(grip.At) }), modifiers),
            Placed = unit.Placed.Map<Func<Response<double>, Vector2, Option<Key>, KeyModifiers, Option<(Response<double> Value, Key Key)>>>(place =>
                (response, at, nearest, modifiers) => place(response, Unprojected(at), nearest, modifiers)),
        };
    }

    // --- [DISTRIBUTION]

    private Option<View> Spread(IDistribution spread, Scale along) {
        Seq<double> below = toSeq(Range(0, Bins + 1)).Map(edge => spread.ShareBelow(along.AtShare((double)edge / Bins))).Strict();
        Seq<double> shares = below.Zip(below.Tail, static (low, high) => double.Abs(high - low)).Strict();
        double most = shares.Max(0d);
        return from centers in most > 0d ? AxisRange.Validated(Plane.X.Value(0.5f / Bins), Plane.X.Value(1f - 0.5f / Bins)).ToOption() : None
               select (View)new Mark(new Figure.Bars(centers, new Samples(shares.Map(share => Plane.Y.Value((float)(share / most))).ToArray())) { Floor = new Floor.Baseline(Plane.Y.Domain.From) }) {
                   Style = StyleRole.Trace,
               };
    }

    private Pinned Affecting(Knot<double> knot, IDistribution spread, QuantityFormat format, Scale along, Scale up) {
        Vector2 at = new(along.Share(knot.At), up.Share(knot.Value));
        return new(Projected(at), new Text(format.Write(Scale.Percent.Notation, 1d - spread.ShareBelow(knot.At))) { Role = TypeRole.Note, MaxLines = 1, Style = StyleRole.OverlayCaption }) {
            Align = UnitPoint.Clamped(at with { Y = at.Y < 0.5f ? 1f : 0f }),
        };
    }

    // --- [TOOLS]

    private Flex Tooled(Response<double> held, QuantityFormat format, Scale up) {
        Bound<ResponseBlend> blend = Value.Focused(static response => Some(response.Blend), static (response, next) => response with { Blend = next }, new Domain<ResponseBlend>.Offered(Blends)) with {
            Key = new Key.Named(nameof(Response<double>.Blend)).Under(Value.Key),
            Name = Readout.Words.Write(format.Culture, "Curve.Blend"),
        };
        return new Flex(PhysicalAxis.Horizontal, Seq<View>(new ChoiceField<ResponseBlend>(new Chosen<ResponseBlend>.One(blend))) + Tools
            + Fitting(held, format).ToSeq()
            + Distribution.Map(spread => (View)new Text(Readout.Words.Write(format.Culture, "Curve.Acts", ("share", format.Write(Scale.Percent.Notation, Acting(held, spread, up))))) {
                Role = TypeRole.Note, MaxLines = 1, Style = StyleRole.Caption,
            }).ToSeq()) { Gap = Gap.Row, Align = UnitPoint.Center, Wraps = true, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } };
    }

    private Option<View> Fitting(Response<double> held, QuantityFormat format)
        => from spread in Distribution
           where held.Measure == ResponseMeasure.Value && spread.Least < spread.Most
               && held.Knots is [{ At: var first }, .., { At: var last }] && (first, last) != (spread.Least, spread.Most)
           let label = Readout.Words.Write(format.Culture, "Curve.Fit")
           select (View)(Buttons.Pressable([new Text(label) { Role = TypeRole.Label, MaxLines = 1 }],
               Some<Interaction>(new Interaction.Press(_ => Value.Edited(new Edit<Response<double>>(EditPhase.Commit, response => response.Fitted(spread.Least, spread.Most))))),
               Accessible.Derived with { Label = label }) with { Key = new Key.Named(nameof(Response<double>.Fitted)).Under(Value.Key) });

    private double Acting(Response<double> held, IDistribution spread, Scale up) {
        Func<double, double> level = Fit(held);
        int probes = Bins * 4;
        return (double)toSeq(Range(0, probes)).Filter(probe => up.Share(level(spread.ValueAt((probe + 0.5d) / probes))) > 1e-3f).Count / probes;
    }

    private Grid Listed(Response<double> held, QuantityFormat format, Scale along, Scale up) {
        string placed = AlongName.IfNone(() => Readout.Words.Write(format.Culture, "Curve.Input"));
        string level = UpName.IfNone(() => Readout.Words.Write(format.Culture, "Curve.Output"));
        Option<IDistribution> shared = Distribution.Filter(_ => held.Measure == ResponseMeasure.Value);
        return new Grid(new Tracks(toSeq(Enumerable.Repeat<Sizing>(Sizing.Fill, shared.IsSome ? 3 : 2))), held.Knots.Map((_, index) => {
            Scale between = along.Within(index > 0 ? held.Knots[index - 1].At : along.Low.At, index + 1 < held.Knots.Count ? held.Knots[index + 1].At : along.High.At);
            return Seq(Typed(index, placed, between, static knot => knot.At, static (knot, at) => knot with { At = at }))
                + shared.Map(spread => Typed(index, Readout.Words.Write(format.Culture, "Curve.Affects"), Scale.Percent,
                    knot => 1d - spread.ShareBelow(knot.At), (knot, share) => knot with { At = spread.ValueAt(1d - share) })).ToSeq()
                + Seq(Typed(index, level, up, static knot => knot.Value, static (knot, value) => knot with { Value = value }));
        })) { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } };
    }

    private View Typed(int index, string name, Scale scale, Func<Knot<double>, double> read, Func<Knot<double>, double, Knot<double>> write)
        => new Slider<double>(Value.Focused(response => response.Knots.At(Grips.Keyed(index)).Map(read),
            (response, number) => response with { Knots = response.Knots.Map((knot, at) => at == index ? write(knot, number) : knot) },
            new Domain<double>.Measured(scale)) with { Key = new Key.Named(name).Under(Grips.Keyed(index)).Under(Value.Key), Name = name }) { Kind = ControlKind.Scrub };
}
