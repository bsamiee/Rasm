using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using MathNet.Numerics.Statistics;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Plotted(Key Key, string Label, Figure Figure) {
    private const double Deviations = 9d;
    private const double Tail = 3d;

    public Plotted(string label, Figure figure) : this(new Key.Named(label), label, figure) { }

    public Option<StyleRole> Role { get; init; }
    public Option<ColorValue> Color { get; init; }
    public Option<double> Value { get; init; }
    public Option<Vector2> LabelAt { get; init; }

    public static Fin<Plotted> Histogram(Key key, string label, Samples samples)
        => Fault.Unless(samples.Extent.IsSome, UIReason.Missing, samples.Values.Length)
            .Bind(_ => Histogram(key, label, samples, samples.Reach.Cuts(1f / (float)(Math.Log2(samples.Values.Length) + 1d))));

    public static Fin<Plotted> Histogram(Key key, string label, Samples samples, Seq<float> edges) {
        float[] cuts = [.. edges];
        return Fault.Unless(cuts.Length > 1 && cuts.All(float.IsFinite) && cuts.Zip(cuts.Skip(1)).All(static bin => bin.First < bin.Second), UIReason.Order, edges)
            .Bind(_ => Binned(samples, cuts))
            .Map(figure => new Plotted(key, label, figure));
    }

    public static Fin<Plotted> Density(Key key, string label, Samples samples, Option<Factor> bandwidth = default, Option<AxisRange> domain = default, int count = 256)
        => from _ in (Fault.Unless(count > 1, UIReason.Range, count), Fault.Unless(samples.Extent.IsSome, UIReason.Missing, samples.Values.Length)).Apply(static (_, _) => unit).As()
           let ordered = Ordered(samples)
           from smoothing in bandwidth.Match(Some: static held => Pure(held), None: () => Factor.Validated((float)Smoothing(ordered)))
           from across in domain.Match(Some: static held => Pure(held), None: () => AxisRange.Validated((float)(ordered[0] - Tail * (float)smoothing), (float)(ordered[^1] + Tail * (float)smoothing)))
           select new Plotted(key, label, new Figure.Curve(across, new Samples(Generate.LinearSpacedMap(count, across.From, across.To, at => (float)Estimated(ordered, at, (float)smoothing)))) {
               Fill = new Floor.Baseline(0f),
               Interpolation = Interpolation.Monotone,
           });

    public static Fin<Plotted> Regression(Key key, string label, Seq<Vector2> points, int order) {
        Seq<Vector2> placed = points.Filter(static point => float.IsFinite(point.X) && float.IsFinite(point.Y)).Strict();
        float[] across = [.. placed.Map(static point => point.X)];
        return from _ in Fault.Unless(order >= 0 && order < across.Distinct().Count(), UIReason.Range, (order, points.Count))
               from domain in Reach.Of(across).Range.ToFin(Fault.Of(UIReason.Missing, points.Count))
               let fit = Fit.PolynomialFunc([.. across.Select(x => Centered(domain, x))], [.. placed.Map(static point => (double)point.Y)], order)
               select new Plotted(key, label, new Figure.Graph(domain, at => (float)fit(Centered(domain, at))));
    }

    public static Plotted Arranged(Arranged arranged, string label) => new(arranged.Key, label, arranged.Figure) { Value = (double)arranged.Weight, LabelAt = arranged.At };

    private static double Centered(AxisRange domain, float at) => 2d * ((double)at - domain.Mid) / domain.Span;

    private static double[] Ordered(Samples samples) => [.. samples.Finite.Order()];

    private static double Smoothing(double[] ordered) {
        double deviation = ArrayStatistics.StandardDeviation(ordered);
        double quartiles = SortedArrayStatistics.InterquartileRange(ordered) / 1.34d;
        double spread = Seq(double.MinNumber(deviation, quartiles), deviation, Math.Abs(ordered[0]), 1d).Find(static held => held > 0d).IfNone(1d);
        return 0.9d * spread * Math.Pow(ordered.Length, -0.2d);
    }

    private static int Rank(double[] ordered, double highest) => ~System.Array.BinarySearch(ordered, Math.BitIncrement((float)highest));

    private static double Estimated(double[] ordered, double at, double bandwidth) {
        ReadOnlySpan<double> near = ordered.AsSpan(Rank(ordered, at - Deviations * bandwidth)..Rank(ordered, at + Deviations * bandwidth));
        using SpanOwner<double> weights = SpanOwner<double>.Allocate(near.Length);
        TensorPrimitives.Subtract(near, at, weights.Span);
        TensorPrimitives.Multiply(weights.Span, weights.Span, weights.Span);
        TensorPrimitives.Multiply(weights.Span, -0.5d / (bandwidth * bandwidth), weights.Span);
        TensorPrimitives.Exp(weights.Span, weights.Span);
        return TensorPrimitives.Sum<double>(weights.Span) * Constants.InvSqrt2Pi / (ordered.Length * bandwidth);
    }

    private static Fin<Figure> Binned(Samples samples, float[] edges) {
        double[] ordered = Ordered(samples);
        int[] ranks = [Rank(ordered, MathF.BitDecrement(edges[0])), .. edges.Skip(1).Select(edge => Rank(ordered, edge))];
        float[] counts = [.. ranks.Window(2, static pair => (float)(pair[1] - pair[0]))];
        float width = edges[1] - edges[0];
        float center = edges[0] + width / 2f;
        return edges.Zip(edges.Skip(1)).All(bin => Precision.AlmostEqualRelative(bin.Second - bin.First, width))
            ? AxisRange.Validated(center, center + width * int.Max(1, counts.Length - 1)).Map(domain => (Figure)new Figure.Bars(domain, new Samples(counts)))
            : new Figure.Path([
                new Vector2(edges[0], 0f),
                .. counts.SelectMany((count, bin) => (Vector2[])[new(edges[bin], count), new(edges[bin + 1], count)]),
                new Vector2(edges[^1], 0f),
            ]) { Closed = true };
    }
}

[SmartEnum]
public sealed partial class Stacking {
    public static readonly Stacking Overlap = new(static (series, _) => series);
    public static readonly Stacking Stacked = new(static (series, _) => Summed(series, static _ => 1f));
    public static readonly Stacking Grouped = new(Dodged);
    public static readonly Stacking Normalized = new(static (series, _) => Summed(series, static total => total is 0f ? 1f : total));

    [UseDelegateFromConstructor]
    internal partial Fin<Seq<Plotted>> Arranged(Seq<Plotted> series, PlotPlane plane);

    private static Fin<Seq<Plotted>> Summed(Seq<Plotted> series, Func<float, float> whole)
        => from layers in series.Traverse(static plotted => plotted.Figure.SwitchPartially<Key, Fin<(AxisRange Domain, ReadOnlyMemory<float> Values, Func<Samples, Samples, Figure> Rebuilt)>>(
            plotted.Key,
            @default: static (key, _) => Fault.Of(UIReason.Range, key),
            curve: static (_, curve) => Pure((curve.Domain, curve.Samples.Values, fun((Samples baseline, Samples upper) => (Figure)(curve with { Samples = upper, Fill = curve.Fill.Map(_ => (Floor)new Floor.Lower(baseline)) })))),
            bars: static (_, bars) => Pure((bars.Domain, bars.Values.Values, fun((Samples baseline, Samples upper) => (Figure)(bars with { Values = upper, Floor = new Floor.Lower(baseline) })))))).As()
           from aligned in Fault.Unless(layers.ForAll(layer => layer.Domain == layers[0].Domain && layer.Values.Length == layers[0].Values.Length), UIReason.Range, layers.Map(static layer => (layer.Domain, layer.Values.Length)))
           let empty = new float[layers.Head.Map(static layer => layer.Values.Length).IfNone(0)]
           let sums = layers.Fold((Above: empty, Below: empty, Bounds: Seq<(float[] Lower, float[] Upper)>()), static (held, layer) => {
               float[] lower = [.. held.Above.Zip(held.Below, layer.Values.ToArray()).Select(static at => at.Third < 0f ? at.Second : at.First)];
               float[] upper = new float[lower.Length];
               TensorPrimitives.Add(lower, layer.Values.Span, upper);
               return (Settled(held.Above, upper, float.Max), Settled(held.Below, upper, float.Min), held.Bounds.Add((lower, upper)));
           })
           let wholes = (float[])[.. sums.Above.Zip(sums.Below, (above, below) => whole(above - below))]
           select series.Map((plotted, index) => plotted with { Figure = layers[index].Rebuilt(Shared(sums.Bounds[index].Lower, wholes), Shared(sums.Bounds[index].Upper, wholes)) });

    private static float[] Settled(float[] sums, float[] next, Func<float, float, float> farther) => [.. sums.Zip(next, (sum, to) => float.IsFinite(to) ? farther(sum, to) : sum)];

    private static Samples Shared(float[] bounds, float[] wholes) {
        float[] shares = new float[bounds.Length];
        TensorPrimitives.Divide(bounds, wholes, shares);
        return new Samples(shares);
    }

    private static Fin<Seq<Plotted>> Dodged(Seq<Plotted> series, PlotPlane plane)
        => series.Map(static (plotted, index) => (Plotted: plotted, Index: index)).Traverse(held => held.Plotted.Figure is Figure.Bars bars
            ? from width in Fraction.Validated((float)bars.Width / series.Count)
              let offset = ((held.Index + 0.5f) / series.Count - 0.5f) * (float)bars.Width * plane.Bandwidth * (float)bars.Values.Slot(bars.Domain)
              from domain in AxisRange.Validated(bars.Domain.From + offset, bars.Domain.To + offset)
              select held.Plotted with { Figure = bars with { Domain = domain, Width = width } }
            : Fault.Of(UIReason.Range, held.Plotted.Key, held.Index)).As();
}

public sealed record ColorAxis(Axis Axis, ColorRamp Ramp) {
    public Option<AxisRange> Shown { get; init; }
    public Option<Func<Edit<AxisRange>, IO<Unit>>> Filtered { get; init; }

    internal Option<ColorValue> Threshold(float value) => Ramp.Valued(Axis.Fraction(value));

    internal static DataSeries Series(Option<ColorAxis> color, uint ordinal, Option<ColorValue> fixedColor, Option<double> value)
        => new(ordinal) { Color = fixedColor, Value = value.Map(held => color.Map(axis => (double)axis.Axis.Fraction((float)held)).IfNone(held)) };

    internal static bool Shows(Option<ColorAxis> color, Option<double> value)
        => color.ForAll(axis => value.ForAll(held => axis.Shown.ForAll(range => axis.Axis.Contains(range, (float)held))));

    internal static StyleSheet Sheet(Option<ColorAxis> color) => color.Map(static axis => new StyleSheet(HashMap((StyleRole.Series, new ViewStyle { Scale = axis.Ramp })))).IfNone(StyleSheet.Empty);
}

public sealed record Brush(PlotPlane Value, Func<Edit<PlotPlane>, IO<Unit>> Edited) {
    internal View Drawn(PlotPlane plane)
        => new Handles<PlotPlane>(Value, Points.Fixed(Value.Dimensions.Bind(held => AxisRange.Ends.Map(end => End(plane, held.Along, end)))) with {
            Placed = (brush, at, _) =>
                from banded in brush.Dimensions.Fold(Some(brush), (held, free) =>
                    from current in held
                    from band in Banded(plane, free.Along)
                    let under = free.Along.Of(at) - 0.5f
                    from range in AxisRange.Validated(band.Edge(under, 0), band.Edge(under, 1)).ToOption()
                    from next in current.WithDomain(free.Along, range)
                    select next)
                select (banded, (Key)new Key.Ordinal(1u)),
        }, Edited) { BackgroundCursor = CursorShape.Crosshair }.Drawn(plane, [
            new View.Mark(new Figure.Region { First = Value.Dimension(PhysicalAxis.Horizontal).Map(static axis => axis.Domain), Second = Value.Dimension(PhysicalAxis.Vertical).Map(static axis => axis.Domain) }) {
                Role = StyleRole.Selection,
            },
        ]);

    private static Lens<PlotPlane, Vector2> End(PlotPlane plane, PhysicalAxis along, Lens<AxisRange, float> end)
        => Lens<PlotPlane, Vector2>.New(
            brush => along.With(plane.Center, brush.Dimension(along).Map(axis => end.Get(axis.Domain)).IfNone(along.Of(plane.Center))),
            to => brush => brush.Dimension(along)
                .Bind(axis => brush.WithDomain(along, end.Set(Banded(plane, along).Map(band => band.Edge(along.Of(to), 0)).IfNone(along.Of(to)), axis.Domain)))
                .IfNone(brush));

    private static Option<Axis.Band> Banded(PlotPlane plane, PhysicalAxis along) => plane.Dimension(along).Bind(static axis => Optional(axis as Axis.Band));
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Legend {
    private static readonly Figure s_line = new Figure.Path([new Vector2(0f, 0.5f), new Vector2(1f, 0.5f)]);
    private static readonly Figure s_area = new Figure.Region();

    internal static View.Mark Strip { get; } =
        new(new Figure.Field(Marks.Steps, 1, new Samples(Generate.LinearSpacedMap(Marks.Steps, 0.5d / Marks.Steps, 1d - 0.5d / Marks.Steps, static at => (float)at)))) { Role = StyleRole.Well };

    public abstract View Drawn { get; }

    internal static Option<Legend> Of(Option<ColorAxis> color, Option<Swatches> swatches) => color.Map(static axis => (Legend)new Ramp(axis)) | swatches.Map(static held => (Legend)held);

    internal static StyleSheet Scaled(ColorRamp ramp)
        => new(HashMap((StyleRole.Well, ViewStyle.Unpainted with { Fills = Seq<Material>(new Material.Solid(new ColorValue.Data())), Scale = ramp })));

    public sealed record Swatches(Seq<Plotted> Series) : Legend {
        public Option<Selection> Shown { get; init; }
        public Option<Func<Edit<Selection>, IO<Unit>>> Toggled { get; init; }

        internal Selection Visible => Shown.IfNone(() => new Selection.Many(toHashSet(Series.Map(static plotted => plotted.Key))));

        public override View Drawn {
            get {
                Selection visible = Visible;
                Seq<View> rows = Series.Map((plotted, index) => (View)Row(plotted, index, visible.Holds(plotted.Key))).Strict();
                return Toggled.Match(
                    Some: toggled => new Part.Choice(Series.Map(static plotted => plotted.Key), visible, toggled).Drawn(rows, Stacked),
                    None: () => Stacked(rows));
            }
        }

        private static View Stacked(Seq<View> rows) => new View.Flex(PhysicalAxis.Vertical, rows) { Role = StyleRole.Panel };

        private static View.Flex Row(Plotted plotted, int ordinal, bool shown) {
            View key = new View.Plot(PlotPlane.Cartesian.Unit, [new View.Mark(plotted.Figure.SwitchPartially(
                @default: static held => held.Continuous ? s_line : s_area,
                grid: static _ => s_line,
                points: static points => new Figure.Points([new Vector2(0.5f)]) { Marker = points.Marker },
                label: static _ => s_line)) { Role = plotted.Role | Some(StyleRole.Series), Series = ColorAxis.Series(None, (uint)ordinal, plotted.Color, plotted.Value) }]) { Role = StyleRole.Legend };
            return new View.Flex(PhysicalAxis.Horizontal, [shown ? key : key.WithState(StyleState.Disabled), new View.Text([plotted.Label]) { Role = StyleRole.Label }]) {
                Baseline = Baseline.Cap,
                Accessible = new Accessible { Label = plotted.Label },
            };
        }
    }

    public sealed record Ramp(ColorAxis Axis) : Legend {
        public override View Drawn {
            get {
                PlotPlane.Track plane = new(PhysicalAxis.Horizontal, Axis.Axis);
                return new View.Plot(plane, [
                    Axis.Filtered.Match(Some: filtered => new Handles<AxisRange>(Axis.Shown.IfNone(Axis.Axis.Domain), Filter, filtered).Drawn(plane, [Strip]), None: static () => Strip),
                ]) {
                    Role = StyleRole.Legend,
                    Guides = [new Guide(PhysicalAxis.Horizontal)],
                    Sheet = Scaled(Axis.Ramp),
                }.Stretched(plane.Along);
            }
        }

        private static Points<AxisRange> Filter { get; } = Points.Fixed(AxisRange.Ends.Map(static end =>
            Lens<AxisRange, Vector2>.New(range => new Vector2(end.Get(range), 0.5f), to => range => end.Set(to.X, range))).Strict());
    }
}

public sealed record Chart(Seq<Plotted> Series) {
    private static readonly Func<Reach, Fin<Axis>> s_fitted = static reach => new Axis.Linear(reach.Rounded);

    private readonly Option<Seq<Guide>> _guides;

    public Chart(PlotPlane plane, Seq<Plotted> series) : this(series) => Plane = plane;

    public Option<PlotPlane> Plane { get; init; }
    public Func<Reach, Fin<Axis>> X { get; init; } = s_fitted;
    public Func<Reach, Fin<Axis>> Y { get; init; } = s_fitted;
    public Seq<Guide> Guides {
        get => _guides.IfNone(() => Plane.Map(static plane => plane.Dimensions.Map(static held => held.Along)).IfNone(toSeq(PhysicalAxis.Items)).Map(static along => new Guide(along)));
        init => _guides = value;
    }
    public Stacking Stacking { get; init; } = Stacking.Overlap;
    public Option<ColorAxis> Color { get; init; }
    public UnitPoint LegendAlign { get; init; } = new(Fraction.MaxValue, Fraction.MinValue);
    public Option<Brush> Brush { get; init; }
    public Option<Part.Viewport> Navigation { get; init; }
    public Option<Func<Option<Nearest>, IO<Unit>>> Pointed { get; init; }
    public Option<Selection> Shown { get; init; }
    public Option<Func<Edit<Selection>, IO<Unit>>> Toggled { get; init; }
    public Selection Selection { get; init; } = Selection.Unselected;
    public Option<Func<Edit<Selection>, IO<Unit>>> Selected { get; init; }

    public Fin<PlotPlane> Fitted => Laid.Map(static laid => laid.Plane);

    private Legend.Swatches Swatches => new(Series) { Shown = Shown, Toggled = Toggled };

    private Fin<(PlotPlane Plane, Seq<Plotted> Arranged)> Laid
        => Plane.Match(
            Some: plane => Stacking.Arranged(Series, plane).Map(arranged => (plane, arranged)),
            None: () => from x in X(Reached(Series, PhysicalAxis.Horizontal))
                        from arranged in Stacking.Arranged(Series, new PlotPlane.Track(PhysicalAxis.Horizontal, x))
                        from y in Y(Reached(arranged, PhysicalAxis.Vertical))
                        select ((PlotPlane)new PlotPlane.Cartesian(x, y), arranged));

    private Reach Reached(Seq<Plotted> series, PhysicalAxis along)
        => Swatches.Visible switch { var visible => series.Filter(plotted => visible.Holds(plotted.Key)).Fold(Reach.Empty, (held, plotted) => held.Joined(plotted.Figure.Reached(along))) };

    public Fin<View> Drawn(CultureInfo culture)
        => Laid.Map(laid => {
            (PlotPlane plane, Seq<Plotted> arranged) = laid;
            Legend.Swatches swatches = Swatches;
            Selection visible = swatches.Visible;
            string title = culture.TextInfo.Listed(Series.Map(static plotted => plotted.Label));
            Seq<View> marks = arranged.Map((plotted, index) => Marked(plotted, index, visible.Holds(plotted.Key))).Strict();
            HashMap<Key, Plotted> keyed = toHashMap(arranged.Map(static plotted => (plotted.Key, plotted)));
            Seq<View> layered = Selected.Match(
                Some: selected => Seq(new Part.Choice(arranged.Map(static plotted => plotted.Key), Selection, selected).Drawn(marks, members => new View.Plot(plane, members).Grown)),
                None: () => marks);
            View plot = new View.Plot(plane, layered + arranged.Choose(Pinned) + Brush.Map(brush => brush.Drawn(plane)).ToSeq()) {
                Role = StyleRole.Well,
                Width = Sizing.Grow.Unit,
                Guides = Guides,
                Pointed = Pointed,
                Crosshair = Some<Func<Nearest, View>>(nearest => Crossed(plane, nearest, keyed, culture)),
                Part = Navigation.Map(static viewport => (Part)viewport),
                Accessible = new Accessible { Role = AccessRole.Image, Label = title, Chart = Described(plane, arranged, title) },
                Sheet = ColorAxis.Sheet(Color),
            };
            return Legend.Of(Color, Some(swatches).Filter(_ => Series.Count > 1 || Toggled.IsSome)).Match(
                Some: legend => new View.Overlay(plot, [legend.Drawn with { Align = LegendAlign }]),
                None: () => plot);
        });

    private View Marked(Plotted plotted, int ordinal, bool shown) {
        View mark = new View.Mark(plotted.Figure) { Key = plotted.Key, Role = plotted.Role | Some(StyleRole.Series), Series = ColorAxis.Series(Color, (uint)ordinal, plotted.Color, plotted.Value) };
        return shown && ColorAxis.Shows(Color, plotted.Value) ? mark : mark.WithState(StyleState.Disabled);
    }

    private static Option<View> Pinned(Plotted plotted)
        => plotted.LabelAt.Map(at => (View)new View.Pin(at, new View.Text([plotted.Label]) { Role = StyleRole.Label }) { Align = UnitPoint.Center });

    private static View Crossed(PlotPlane plane, Nearest nearest, HashMap<Key, Plotted> keyed, CultureInfo culture) {
        AxisRange across = plane.Ruler(PhysicalAxis.Vertical).Domain;
        Seq<(Plotted Plotted, Datum Datum)> read = toSeq<(Key Key, Datum Value)>(nearest.Data).Choose(held => keyed.Find(held.Key).Map(plotted => (plotted, held.Value))).Strict();
        return new View.Plot(plane,
            read.Map(static held => held.Datum.Value.X).Distinct().Map(at => (View)new View.Mark(new Figure.Path([new Vector2(at, across.From), new Vector2(at, across.To)])) { Role = StyleRole.Crosshair })
            + read.Head.Map(first => (View)new View.Pin(first.Datum.Value, new View.Flex(PhysicalAxis.Vertical, read.Map(held => (View)new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text([held.Plotted.Label]) { Role = StyleRole.Label },
                new View.Text([plane.Spoken(held.Datum.Value, culture)]),
            ]))) { Role = StyleRole.Readout })).ToSeq()).Grown;
    }

    private ChartDescription Described(PlotPlane plane, Seq<Plotted> arranged, string title) {
        HashMap<PhysicalAxis, string> titles = toHashMap(Guides.Choose(static guide => guide.Title.Map(text => (guide.Along, text))));
        return new ChartDescription(
            title,
            plane.Dimensions.Map(held => new AxisDescription(titles.Find(held.Along), held.Axis)),
            arranged.Map(static plotted => new SeriesDescription(plotted.Label, plotted.Figure)));
    }
}
