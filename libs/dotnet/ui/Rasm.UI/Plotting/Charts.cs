using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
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

    public Option<StyleRole> Role { get; init; }
    public Option<ColorValue> Color { get; init; }
    public Option<double> Value { get; init; }
    public Option<Vector2> LabelAt { get; init; }

    public static Fin<Plotted> Histogram(Key key, string label, Samples samples, Seq<float> edges) {
        float[] cuts = [.. edges];
        return Fault.Unless(cuts.Length > 1 && cuts.Zip(cuts.Skip(1)).All(static bin => bin.First < bin.Second), UIReason.Order, edges)
            .Bind(_ => Binned(samples, cuts))
            .Map(figure => new Plotted(key, label, figure));
    }

    public static Fin<Plotted> Density(Key key, string label, Samples samples, Factor bandwidth, AxisRange domain, int count)
        => (Fault.Unless(count > 1, UIReason.Range, count), Fault.Unless(samples.Extent.IsSome, UIReason.Missing, samples.Values.Length)).Apply((_, _) => {
            double[] sorted = samples.Finite;
            System.Array.Sort(sorted);
            return new Plotted(key, label, new Figure.Curve(domain, new Samples(Generate.LinearSpacedMap(count, domain.From, domain.To, at => (float)Estimated(sorted, at, (float)bandwidth)))) {
                Fill = new Floor.Baseline(0f),
                Interpolation = Interpolation.Monotone,
            });
        }).As();

    public static Fin<Plotted> Regression(Key key, string label, Seq<Vector2> points, int order) {
        (double[] across, double[] up) = ([.. points.Map(static point => (double)point.X)], [.. points.Map(static point => (double)point.Y)]);
        return Fault.Unless(order >= 0 && order < points.Count, UIReason.Range, (order, points.Count))
            .Bind(_ => AxisRange.Validated((float)TensorPrimitives.Min(across), (float)TensorPrimitives.Max(across)))
            .Map(domain => Fit.PolynomialFunc(across, up, order) switch { var fit => new Plotted(key, label, new Figure.Graph(domain, at => (float)fit(at))) });
    }

    public static Plotted Arranged(Arranged arranged, string label) => new(arranged.Key, label, arranged.Figure) { Value = (double)arranged.Weight, LabelAt = arranged.At };

    private static double Estimated(double[] sorted, double at, double bandwidth) {
        int Rank(double value) => System.Array.BinarySearch(sorted, value) switch { < 0 and var missed => ~missed, var found => found };
        ReadOnlySpan<double> near = sorted.AsSpan(Rank(at - (Deviations * bandwidth))..Rank(at + (Deviations * bandwidth)));
        using SpanOwner<double> weights = SpanOwner<double>.Allocate(near.Length);
        TensorPrimitives.Subtract(near, at, weights.Span);
        TensorPrimitives.Divide(weights.Span, bandwidth, weights.Span);
        TensorPrimitives.Multiply(weights.Span, weights.Span, weights.Span);
        TensorPrimitives.Multiply(weights.Span, -0.5d, weights.Span);
        TensorPrimitives.Exp(weights.Span, weights.Span);
        return TensorPrimitives.Sum<double>(weights.Span) * Constants.InvSqrt2Pi / (sorted.Length * bandwidth);
    }

    private static Fin<Figure> Binned(Samples samples, float[] edges) {
        int bins = edges.Length - 1;
        Dictionary<int, int> held = MemoryMarshal.ToEnumerable(samples.Values)
            .Select(value => System.Array.BinarySearch(edges, value) switch { < 0 and var missed => ~missed - 1, var found => int.Max(0, found - 1) })
            .Where(bin => bin >= 0 && bin < bins).CountBy(identity).ToDictionary();
        float[] counts = [.. Enumerable.Range(0, bins).Select(bin => (float)held.GetValueOrDefault(bin))];
        float width = edges[1] - edges[0];
        float center = edges[0] + (width / 2f);
        return edges.Zip(edges.Skip(1)).All(bin => Precision.AlmostEqualRelative(bin.Second - bin.First, width))
            ? AxisRange.Validated(center, center + (width * int.Max(1, bins - 1))).Map(domain => (Figure)new Figure.Bars(domain, new Samples(counts)))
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
    public static readonly Stacking Stacked = new(static (series, _) => Summed(series, identity));
    public static readonly Stacking Grouped = new(Dodged);
    public static readonly Stacking Normalized = new(static (series, _) => Summed(series, static sums => {
        float[] totals = System.Array.ConvertAll(sums[^1], static total => total is 0f ? 1f : total);
        sums.Iter(sum => TensorPrimitives.Divide(sum, totals, sum));
        return sums;
    }));

    [UseDelegateFromConstructor]
    internal partial Fin<Seq<Plotted>> Arranged(Seq<Plotted> series, PlotPlane plane);

    private static Fin<Seq<Plotted>> Summed(Seq<Plotted> series, Func<Seq<float[]>, Seq<float[]>> transform)
        => from layers in series.Traverse(static plotted => plotted.Figure.SwitchPartially<Key, Fin<(AxisRange Domain, ReadOnlyMemory<float> Values, Func<Samples, Samples, Figure> Rebuilt)>>(
            plotted.Key,
            @default: static (key, _) => Fault.Of(UIReason.Range, key),
            curve: static (_, curve) => Pure((curve.Domain, curve.Samples.Values, fun((Samples baseline, Samples upper) => (Figure)(curve with { Samples = upper, Fill = curve.Fill.Map(_ => (Floor)new Floor.Lower(baseline)) })))),
            bars: static (_, bars) => Pure((bars.Domain, bars.Values.Values, fun((Samples baseline, Samples upper) => (Figure)(bars with { Values = upper, Floor = new Floor.Lower(baseline) })))))).As()
           from aligned in Fault.Unless(layers.ForAll(layer => layer.Domain == layers[0].Domain && layer.Values.Length == layers[0].Values.Length), UIReason.Range, layers.Map(static layer => (layer.Domain, layer.Values.Length)))
           let values = layers.Map(static layer => layer.Values)
           let bounds = transform(values.Scan(new float[values.Head.Map(static held => held.Length).IfNone(0)], static (sum, held) => Combined(sum, held.Span, TensorPrimitives.Add)).Strict())
           select series.Map((plotted, index) => plotted with { Figure = layers[index].Rebuilt(new Samples(bounds[index]), new Samples(bounds[index + 1])) });

    private static Fin<Seq<Plotted>> Dodged(Seq<Plotted> series, PlotPlane plane)
        => series.Map(static (plotted, index) => (Plotted: plotted, Index: index)).Traverse(held => held.Plotted.Figure is Figure.Bars bars
            ? from width in Fraction.Validated((float)bars.Width / series.Count)
              let offset = (((held.Index + 0.5f) / series.Count) - 0.5f) * (float)bars.Width * plane.Bandwidth * bars.Values.Slot(bars.Domain)
              from domain in AxisRange.Validated(bars.Domain.From + offset, bars.Domain.To + offset)
              select held.Plotted with { Figure = bars with { Domain = domain, Width = width } }
            : Fault.Of(UIReason.Range, held.Plotted.Key, held.Index)).As();

    private static float[] Combined(float[] sum, ReadOnlySpan<float> values, Action<ReadOnlySpan<float>, ReadOnlySpan<float>, Span<float>> combine) {
        float[] next = new float[sum.Length];
        combine(sum, values, next);
        return next;
    }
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
        new(new Figure.Field(Marks.Steps, 1, new Samples(Generate.LinearSpacedMap(Marks.Steps, 0.5d / Marks.Steps, 1d - (0.5d / Marks.Steps), static at => (float)at)))) { Role = StyleRole.Well };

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

public sealed record Chart(PlotPlane Plane, Seq<Plotted> Series) {
    public Seq<Guide> Guides { get; init; }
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

    public Fin<View> Drawn(CultureInfo culture)
        => Stacking.Arranged(Series, Plane).Map(arranged => {
            Legend.Swatches swatches = new(Series) { Shown = Shown, Toggled = Toggled };
            Selection visible = swatches.Visible;
            string title = culture.TextInfo.Listed(Series.Map(static plotted => plotted.Label));
            Seq<View> marks = arranged.Map((plotted, index) => Marked(plotted, index, visible.Holds(plotted.Key))).Strict();
            HashMap<Key, Plotted> keyed = toHashMap(arranged.Map(static plotted => (plotted.Key, plotted)));
            Seq<View> layered = Selected.Match(
                Some: selected => Seq(new Part.Choice(arranged.Map(static plotted => plotted.Key), Selection, selected).Drawn(marks, members => new View.Plot(Plane, members).Grown)),
                None: () => marks);
            View plot = new View.Plot(Plane, layered + arranged.Choose(Pinned) + Brush.Map(brush => brush.Drawn(Plane)).ToSeq()) {
                Role = StyleRole.Well,
                Width = Sizing.Grow.Unit,
                Guides = Guides,
                Pointed = Pointed,
                Crosshair = Some<Func<Nearest, View>>(nearest => Crossed(nearest, keyed, culture)),
                Part = Navigation.Map(static viewport => (Part)viewport),
                Accessible = new Accessible { Role = AccessRole.Image, Label = title, Chart = Described(arranged, title) },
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

    private View Crossed(Nearest nearest, HashMap<Key, Plotted> keyed, CultureInfo culture) {
        AxisRange across = Plane.Dimension(PhysicalAxis.Vertical).Map(static axis => axis.Domain).IfNone(AxisRange.Unit);
        Seq<(Plotted Plotted, Datum Datum)> read = toSeq<(Key Key, Datum Value)>(nearest.Data).Choose(held => keyed.Find(held.Key).Map(plotted => (plotted, held.Value))).Strict();
        return new View.Plot(Plane,
            read.Map(static held => held.Datum.Value.X).Distinct().Map(at => (View)new View.Mark(new Figure.Path([new Vector2(at, across.From), new Vector2(at, across.To)])) { Role = StyleRole.Crosshair })
            + read.Head.Map(first => (View)new View.Pin(first.Datum.Value, new View.Flex(PhysicalAxis.Vertical, read.Map(held => (View)new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text([held.Plotted.Label]) { Role = StyleRole.Label },
                new View.Text([Plane.Spoken(held.Datum.Value, culture)]),
            ]))) { Role = StyleRole.Readout })).ToSeq()).Grown;
    }

    private ChartDescription Described(Seq<Plotted> arranged, string title) {
        HashMap<PhysicalAxis, string> titles = toHashMap(Guides.Choose(static guide => guide.Title.Map(text => (guide.Along, text))));
        return new ChartDescription(
            title,
            Plane.Dimensions.Map(held => new AxisDescription(titles.Find(held.Along), held.Axis)),
            arranged.Map(static plotted => new SeriesDescription(plotted.Label, plotted.Figure)));
    }
}
