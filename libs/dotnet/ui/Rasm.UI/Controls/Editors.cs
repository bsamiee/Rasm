using System.Globalization;
using System.Numerics;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GradientEditor(ColorRamp Value, Func<Edit<ColorRamp>, IO<Unit>> Edited) {
    private static readonly PlotPlane.Track s_track = PlotPlane.Track.Unit(PhysicalAxis.Horizontal);

    public Selection Selection { get; init; } = Selection.Unselected;
    public Option<Func<Edit<Selection>, IO<Unit>>> Selected { get; init; }

    public View Drawn
        => new Handles<ColorRamp>(Value, Stops, Edited) {
            Selection = Selection,
            Selected = Selected,
            Handle = (key, at) => new View.Pin(at, new View.Box { Role = StyleRole.Stop, States = Selection.Holds(key) ? [StyleState.Selected] : [] }) { Align = UnitPoint.Center },
        }.Drawn(s_track, [Legend.Strip]) with {
            Sheet = Legend.Scaled(Value),
        };

    private static Points<ColorRamp> Stops { get; } =
        Points.Listed(
            static (ColorRamp ramp) => ramp.Stops,
            static stop => new Vector2((float)stop.At, 0.5f),
            static (stop, to) => Fraction.Validated(to.X).ToOption().Map(at => stop with { At = at }),
            static (ramp, stops) => stops.IsEmpty ? None : Some((ramp.WithStops(stops.Map(static held => held.Item)), stops.Map(static held => held.Key))),
            static (ramp, at) =>
                from position in Fraction.Validated(at.X).ToOption()
                from color in ramp.At(position)
                select new Stop(color, position),
            order: Some<Comparison<Stop>>(static (left, right) => left.At.CompareTo(right.At)));
}

public sealed record CurveEditor(PlotPlane.Cartesian Plane, Seq<Vector2> Knots, Func<float, float> Fit, Func<Edit<Seq<Vector2>>, IO<Unit>> Edited) {
    public Seq<Func<float, float>> References { get; init; }
    public Option<Samples> Underlay { get; init; }
    public Seq<View> Background { get; init; }
    public DataSeries Series { get; init; } = new(0);
    public Selection Selection { get; init; } = Selection.Unselected;
    public Option<Func<Edit<Selection>, IO<Unit>>> Selected { get; init; }

    public View Drawn
        => new Handles<Seq<Vector2>>(Knots, Points.Listed(
            static (Seq<Vector2> knots) => knots,
            static knot => knot,
            static (_, to) => Some(to),
            static (_, knots) => Some((knots.Map(static held => held.Item), knots.Map(static held => held.Key))),
            (_, at) => Some(at with { Y = Plane.Y.Constrained(Fit(at.X)) }),
            order: Some<Comparison<Vector2>>(static (left, right) => left.X.CompareTo(right.X))), Edited) { Selection = Selection, Selected = Selected }.Drawn(Plane,
            Background
            + Underlay.Map(underlay => (View)new View.Mark(new Figure.Curve(Plane.X.Domain, underlay) { Fill = new Floor.Baseline(0f) }) { Role = StyleRole.Trace }).ToSeq()
            + Seq<View>(new View.Mark(new Figure.Grid(PhysicalAxis.Horizontal)) { Role = StyleRole.Grid }, new View.Mark(new Figure.Grid(PhysicalAxis.Vertical)) { Role = StyleRole.Grid })
            + (Plane.X == Plane.Y ? Seq<View>(new View.Mark(new Figure.Path([new Vector2(Plane.X.Domain.From), new Vector2(Plane.X.Domain.To)])) { Role = StyleRole.GridFine }) : [])
            + References.Map(reference => (View)new View.Mark(new Figure.Graph(Plane.X.Domain, reference)) { Role = StyleRole.Trace })
            + Seq<View>(new View.Mark(new Figure.Graph(Plane.X.Domain, Fit)) { Role = StyleRole.Series, Series = Series })) with {
            Role = StyleRole.Well,
            Aspect = Factor.Unit,
        };
}

public sealed record Slider(PhysicalAxis Along, AxisRange Domain, Seq<float> Value, Func<Edit<Seq<float>>, IO<Unit>> Edited) {
    public Func<AxisRange, Axis> Track { get; init; } = static range => new Axis.Linear(range);
    public Option<AxisRange> SoftRange { get; init; }
    public Option<float> Step { get; init; }
    public Option<float> Origin { get; init; }
    public Option<Seq<float>> Rest { get; init; }
    public Seq<View> Background { get; init; }
    public StyleRole Role { get; init; } = StyleRole.Track;

    public View Drawn(CultureInfo culture)
        => Placed.Match(
            Succ: axis => Shown(axis, culture),
            Fail: error => {
                View shown = Shown(Laid(SoftRange.IfNone(Domain)), culture).WithState(StyleState.Faulted);
                return shown with { Accessible = shown.Accessible.Combine(new Accessible { Help = error.Message }) };
            });

    private Fin<Axis> Placed {
        get {
            Axis soft = Laid(SoftRange.IfNone(Domain));
            Seq<float> along = Value.Map(soft.Fraction).Strict();
            (float low, float high) = (along.Fold(0f, static (least, at) => float.Min(least, at)), along.Fold(1f, static (most, at) => float.Max(most, at)));
            return low < 0f || high > 1f
                ? AxisRange.Validated(low < 0f ? Bounded(soft.Value((2f * low) - 1f)) : soft.Domain.From, high > 1f ? Bounded(soft.Value(2f * high)) : soft.Domain.To).Map(Laid)
                : soft;
        }
    }

    private Option<float> ValidStep => Step.Filter(static step => float.IsFinite(step) && step > 0f);

    private Axis Laid(AxisRange range) {
        Axis axis = Track(range);
        return axis with { Places = axis.Places || ValidStep.Map(Axis.Digits) };
    }

    private View Shown(Axis axis, CultureInfo culture) {
        PlotPlane.Track plane = new(Along, axis);
        bool filled = Role != StyleRole.Track;
        (Seq<float> ends, Seq<View> entry) = Value is [var only]
            ? (Seq(Origin.IfNone(axis.Domain.From), only), Seq<View>(new View.Layer(new TextField(axis.Formatted(only, culture),
                edit => Edit.Typed(edit, text => axis.Parsed(Domain, text, culture).Map(typed => Seq(Quantized(typed))), Edited)).Drawn) {
                Side = UnitPoint.Center,
                Align = UnitPoint.Center,
                Trigger = new Trigger.Press(),
            }))
            : (Value, []);
        HashSet<StyleState> marks = Edit.Marked(Rest, Some(Value));
        View slid = new Handles<Seq<float>>(Value, Thumbs(plane), Edited) { Rest = Rest }.Drawn(plane,
            (filled ? [] : Seq(new View.Box { Role = Role }.Stretched(Along))) + Background
            + (from first in ends.Head from last in ends.Last from span in Gauge.Span(Along, first, last, Gauge.s_band with { Role = StyleRole.Span }) select span).ToSeq());
        return (filled ? new View.Overlay(slid, Seq(Value.Last.Map(last => (View)new View.Text([culture.TextInfo.Listed(Value.Init.Map(value => axis.Formatted(value, culture)).Add(axis.Spoken(last, culture)))]) {
            Role = StyleRole.Label,
            MaxLines = 1,
            Align = UnitPoint.Center,
            States = marks,
        }).IfNone(() => new View.Box { Role = StyleRole.Checkmark, States = marks.TryAdd(StyleState.Mixed), Align = UnitPoint.Center })) + entry) { Role = Role, States = marks } : slid).Stretched(Along);
    }

    private Points<Seq<float>> Thumbs(PlotPlane.Track plane)
        => new(values => values.Map((value, index) => new HandlePoint(new Key.Ordinal((uint)index), plane.Along.With(new Vector2(0.5f), value))),
            (values, targets, _) => (targets.Fold(values, (held, target) => Moved(held, target.Key, Along.Of(target.At))), [])) {
            Placed = (values, at, nearest) => values.IsEmpty
                ? Some<(Seq<float> Value, Key Key)>((Seq(Quantized(Along.Of(at))), new Key.Ordinal(0u)))
                : nearest.Map(key => (Moved(values, key, Along.Of(at)), key)),
            Incremented = (values, key, sign) =>
                from index in Optional(key as Key.Ordinal).Filter(index => index.Index < (uint)values.Count)
                from value in values.At((int)index.Index)
                select Moved(values, key, value + (sign * ValidStep.IfNone(() => MathF.Pow(10f, -plane.Axis.Decimals)))),
        };

    private Seq<float> Moved(Seq<float> values, Key key, float to)
        => key is Key.Ordinal { Index: var index } && index < (uint)values.Count
            ? values.Map((value, at) => at == (int)index
                ? float.Max(Neighbor(values, at - 1, Domain.Low), float.Min(Neighbor(values, at + 1, Domain.High), Quantized(to)))
                : value)
            : values;

    private static float Neighbor(Seq<float> values, int index, float boundary) => index >= 0 ? values.At(index).IfNone(boundary) : boundary;

    private float Quantized(float shown) => Bounded(ValidStep.Map(step => MathF.Round(shown / step, MidpointRounding.ToEven) * step).IfNone(shown));

    private float Bounded(float value) => float.Clamp(value, Domain.Low, Domain.High);
}

public sealed record Swatch(Unicolour Color, Func<SKRect, IO<Unit>> Pressed) {
    public Option<Func<Unicolour, IO<Unit>>> Dropped { get; init; }

    public View Drawn
        => new Part.Press(Pressed).Drawn(Patch(Color)) with {
            Lift = Lift.Of(_ => new Transfer.Color(Color.ToSKColorF())),
            Drop = Dropped.Map(static dropped => Drop.Of<Transfer.Color>((color, _, _) => dropped(color.Value.ToUnicolour()))),
        };

    public static View.Box Patch(Unicolour colour) => Patch([new Material.Solid(new ColorValue.Fixed(colour))]) with { Accessible = new Accessible { Value = new AccessValue.Text(Hex(colour)) } };

    internal static View.Box Patch(Seq<Material> fills)
        => new() { Role = StyleRole.Field, Width = Sizing.Grow.Unit, Height = Sizing.Grow.Unit, Sheet = new StyleSheet(HashMap((StyleRole.Field, new ViewStyle { Fills = fills }))) };

    internal static string Hex(Unicolour colour) {
        Unicolour shown = colour.MapToRgbGamut(GamutMap.OklchChromaReduction);
        return shown.Alpha.A < 1d ? shown.Hex + shown.Alpha.Hex : shown.Hex;
    }
}

public sealed record SwatchList(Seq<Unicolour> Colors, Selection Selection, Func<Edit<Selection>, IO<Unit>> Selected) {
    public Option<Func<Edit<Seq<Unicolour>>, IO<Unit>>> Edited { get; init; }

    public View Drawn {
        get {
            Seq<Key> keys = Colors.Map(static (_, index) => (Key)new Key.Ordinal((uint)index)).Strict();
            return new Part.Choice(keys, Selection, Selected).Drawn(Colors.Map(static colour => (View)Swatch.Patch(colour)), static items => new View.Flex(PhysicalAxis.Horizontal, items) { Width = Sizing.Grow.Unit }) with {
                Lift = new Lift(moved => IO.lift(moved.Head.Bind(Index).Bind(index => Colors.At(index)).Map(static colour => (Transfer)new Transfer.Color(colour.ToSKColorF())).ToFin(Fault.Of(UIReason.Missing, moved)))),
                Drop = Edited.Map(edited => Drop.Of<Transfer.Color>((color, target, placement) =>
                    edited(Edit.Of(EditPhase.Commit, target.Bind(Index).Map(index => Placed(color.Value.ToUnicolour(), index, placement)).IfNone(() => Colors.Add(color.Value.ToUnicolour())))))),
            };
        }
    }

    private Option<int> Index(Key key) => Optional(key as Key.Ordinal).Filter(ordinal => ordinal.Index < (uint)Colors.Count).Map(static ordinal => (int)ordinal.Index);

    private Seq<Unicolour> Placed(Unicolour colour, int index, Placement placement) {
        (int cut, int resume) = placement.Map(before: (index, index), inside: (index, index + 1), after: (index + 1, index + 1));
        return Colors.Strict().Take(cut).Add(colour) + Colors.Skip(resume);
    }
}

public sealed record ColorPicker(Unicolour Value, Func<Edit<Unicolour>, IO<Unit>> Edited) {
    private static readonly AxisRange s_turn = new(0f, 360f);
    private static readonly ColorRamp s_hues = new ColorRamp.Smooth(Fraction.Partition(4).Map(static at =>
        new Stop(new ColorValue.Fixed(Colored(s_turn.Span * (float)at, 1d, 1d, 1d)), at))) { Space = ColourSpace.Hsb };
    private static readonly Material s_shade = Spread(new ColorValue.Fixed(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d, 0d)), new ColorValue.Fixed(Css.Black), PhysicalAxis.Vertical);
    private static readonly StyleSheet s_unspanned = new(HashMap((StyleRole.Span, ViewStyle.Unpainted)));

    public bool Alpha { get; init; } = true;
    public Option<Unicolour> Rest { get; init; }

    public View Drawn(CultureInfo culture) {
        (double read, double saturation, double brightness) = Value.Hsb.Tuple;
        double hue = double.IsNaN(read) ? 0d : read;
        double alpha = Value.Alpha.A;
        return new View.Flex(PhysicalAxis.Vertical,
            Seq(new Handles<Unicolour>(Value, Points.Fixed([Lens<Unicolour, Vector2>.New(static held => held.Hsb switch { var read => new Vector2((float)read.S, (float)read.B) }, at => _ => Colored(hue, at.X, at.Y, alpha))]), Edited) {
                Rest = Rest,
            }.Drawn(PlotPlane.Cartesian.Unit, [Swatch.Patch([Spread(new ColorValue.Fixed(Css.White), new ColorValue.Fixed(Colored(hue, 1d, 1d, 1d)), PhysicalAxis.Horizontal), s_shade])]) with {
                Aspect = Factor.Unit,
                Width = Sizing.Grow.Unit,
            }, Tracked(s_turn, hue, at => Colored(at, saturation, brightness, alpha), new Material.Gradient(s_hues, new GradientShape.Linear(0f)), culture))
            + (Alpha
                ? Seq(Tracked(AxisRange.Unit, alpha, at => Colored(hue, saturation, brightness, at),
                    Spread(new ColorValue.Fixed(Colored(hue, saturation, brightness, 0d)), new ColorValue.Fixed(Colored(hue, saturation, brightness, 1d)), PhysicalAxis.Horizontal), culture))
                : [])
            + Seq(new TextField(Swatch.Hex(Value), edit => Edit.Typed(edit, static text => Try.lift(() => Optional(Css.FromName(text)).IfNone(() => new Unicolour(text))).Run()
                .MapFail(error => Fault.Of(UIReason.Unreadable, text, inner: error)), Edited)).Drawn)) {
            Width = Sizing.Grow.Unit,
        };
    }

    private View Tracked(AxisRange domain, double value, Func<float, Unicolour> color, Material fill, CultureInfo culture)
        => new Slider(PhysicalAxis.Horizontal, domain, Seq((float)value), edit => Edited(edit.Choose(held => held.Head.Map(color)))) {
            Background = [Swatch.Patch([fill])],
        }.Drawn(culture) with {
            Sheet = s_unspanned,
        };

    private static Unicolour Colored(double hue, double saturation, double brightness, double alpha) => new(ColourSpace.Hsb, hue, saturation, brightness, alpha);

    private static Material.Gradient Spread(ColorValue from, ColorValue to, PhysicalAxis along)
        => new(new ColorRamp.Smooth([new Stop(from, Fraction.MinValue), new Stop(to, Fraction.MaxValue)]) { Space = ColourSpace.Rgb }, new GradientShape.Linear(along.Map(horizontal: 0f, vertical: 90f)));
}

public sealed record Dial(Axis.Periodic Axis, float Value, Func<Edit<float>, IO<Unit>> Edited) {
    public Option<float> Rest { get; init; }

    private PlotPlane.Polar Plane => new(Axis, None);

    public View Drawn
        => new Handles<float>(Value, Points.Fixed([Lens<float, Vector2>.New(static held => new Vector2(held, 1f), at => _ => Axis.Constrained(at.X))]), Edited) { Rest = Rest }
            .Drawn(Plane, [
                new View.Mark(new Figure.Region()) { Role = StyleRole.Track },
                new View.Mark(new Figure.Path([new Vector2(Value, 0f), new Vector2(Value, 1f)])) { Role = StyleRole.Needle },
            ]) with {
            Aspect = Plane.Aspect,
        };
}

public sealed record Scrub(string Label, AxisRange Domain, float Value, Func<Edit<float>, IO<Unit>> Edited) {
    public Func<AxisRange, Axis> Track { get; init; } = static range => new Axis.Linear(range);
    public Option<float> Gearing { get; init; }
    public Option<float> Rest { get; init; }

    public View Handle {
        get {
            PlotPlane.Track plane = new(PhysicalAxis.Horizontal, Track(Domain));
            return new Handles<float>(Value, Points.Scalar(plane, Lens.identity<float>()), Edited) {
                Gearing = Gearing,
                Rest = Rest,
                Handle = (_, _) => new View.Pin(new Vector2(Domain.Low, 0f), new View.Box().Grown) {
                    Role = StyleRole.Label,
                    Span = new Vector2(MathF.Abs(Domain.Span), 1f),
                    Accessible = new Accessible { Label = Label },
                },
            }.Drawn(plane, [new View.Text([Label]) { Role = StyleRole.Label }]) with {
                Width = Sizing.Fit.Content,
            };
        }
    }

    public View Entry(CultureInfo culture) {
        Axis axis = Track(Domain);
        return new View.Text([axis.Formatted(Value, culture)]) {
            MaxLines = 1,
            Width = Sizing.Grow.Unit,
            Edited = Some<Func<Edit<string>, IO<Unit>>>(edit => Edit.Typed(edit, text => axis.Parsed(Domain, text, culture), Edited)),
        };
    }

    public View Drawn(CultureInfo culture) => new View.Flex(PhysicalAxis.Horizontal, [Handle, Entry(culture)]) { Width = Sizing.Grow.Unit };
}
