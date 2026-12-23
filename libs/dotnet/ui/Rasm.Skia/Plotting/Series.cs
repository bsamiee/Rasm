using System.Numerics;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using MathNet.Numerics.Statistics;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class HistogramState {
    public static readonly HistogramState Missing = new();
    public static readonly HistogramState Empty = new();
    public static readonly HistogramState Populated = new();
}

public sealed record HistogramBin(float Low, float High, double Weight, int Count);

public sealed record HistogramSummary(
    Seq<HistogramBin> Bins,
    (double Weight, int Count) Underflow,
    (double Weight, int Count) Overflow,
    (double Weight, int Count) Invalid,
    BinScale Scale) {
    internal static HistogramSummary Measure(Samples values, Option<Samples> weights, Seq<float> cuts, BinScale scale) {
        ImmutableArray<float> edges = [.. cuts];
        ReadOnlySpan<float> edgeSpan = edges.AsSpan();
        ReadOnlySpan<float> items = values.Items.AsSpan();
        ReadOnlySpan<float> mass = weights.Map(static held => held.Items).IfNone([]).AsSpan();
        int count = edges.Length;
        (double Weight, int Count)[] totals = new (double Weight, int Count)[count + 2];
        for (int index = 0; index < items.Length; index++) {
            float item = items[index];
            float weight = mass.IsEmpty ? 1f : mass[index];
            bool valid = weight is >= 0f and < float.PositiveInfinity;
            int slot = valid && float.IsFinite(item)
                ? edgeSpan.BinarySearch(item) switch { < 0 and var next => ~next, var exact => int.Max(1, exact) }
                : count + 1;
            totals[slot] = (totals[slot].Weight + (valid ? weight : 0d), totals[slot].Count + 1);
        }

        return new HistogramSummary(cuts.Zip(cuts.Tail).Map((bin, index) => new HistogramBin(bin.First, bin.Second, totals[index + 1].Weight, totals[index + 1].Count)).Strict(),
            totals[0], totals[count], totals[count + 1], scale);
    }

    public int InRangeCount => Bins.Sum(static bin => bin.Count);
    public double InRangeWeight => Bins.Sum(static bin => bin.Weight);
    public int TotalSamples => InRangeCount + Underflow.Count + Overflow.Count + Invalid.Count;

    public HistogramState State => (Bins.Exists(static bin => bin.Count > 0), Underflow.Count + Overflow.Count + Invalid.Count) switch {
        (true, _) => HistogramState.Populated,
        (_, 0) => HistogramState.Missing,
        _ => HistogramState.Empty,
    };
}

public closed record BinScale {
    public sealed record Linear : BinScale;

    public sealed record Logarithmic(float Base = 2f, float Reference = 1f) : BinScale;

    public Samples Transform(Samples samples)
        => this switch {
            Linear => samples,
            Logarithmic log => Samples.Immutable([.. samples.Items.Select(raw =>
                raw is > 0f and < float.PositiveInfinity ? (float)double.Log((double)raw / log.Reference, log.Base) : float.NaN)]),
        };
}

public sealed record Series(Key Key, string Label, Figure Figure) {
    private const double Tail = 3d;
    private static readonly double s_gaussianSupport = double.Sqrt(-2d * double.Log(double.BitIncrement(1d) - 1d));

    public Option<StyleRole> Role { get; init; }
    public Option<ColorValue> Color { get; init; }
    public Option<double> Value { get; init; }
    public Option<Vector2> LabelAt { get; init; }
    public Option<PlotPlane> Plane { get; init; }
    public Option<string> Unit { get; init; }
    public Option<PlotChannel> Channel { get; init; }
    public Seq<Key> Keys { get; init; }
    public Option<HistogramSummary> HistogramInfo { get; init; }

    public Series(string label, Figure figure) : this(new Key.Named(label), label, figure) { }

    public static Fin<Series> Histogram(Key key, string label, Samples samples, Option<Seq<float>> edges = default)
        => WeightedHistogram(key, label, samples, edges: edges);

    public static Fin<Series> WeightedHistogram(
        Key key,
        string label,
        Samples samples,
        Option<Samples> weights = default,
        Option<Seq<float>> edges = default,
        Option<BinScale> scale = default) {
        BinScale mode = scale.IfNone(static () => new BinScale.Linear());
        return from validWeights in Fault.Unless(weights.ForAll(held => held.Values.Length == samples.Values.Length), SkiaReason.Range, samples.Values.Length)
               from validScale in mode switch {
                   BinScale.Linear => unit,
                   BinScale.Logarithmic log => Fault.Unless(
                       float.IsFinite(log.Base) && log.Base > 1f && float.IsFinite(log.Reference) && log.Reference > 0f,
                       SkiaReason.Range, (log.Base, log.Reference)),
               }
               let transformed = mode.Transform(samples)
               from cuts in edges.Match(
                   Some: static stated => stated.Map(Samples.Canonical).Strict(),
                   None: () => Fault.Unless(transformed.FiniteCount > 0, SkiaReason.Missing, samples.Items.Length)
                       .Map(_ => transformed.Reach.Cuts(1f / (float)(Math.Log2(transformed.FiniteCount) + 1d))))
               let bins = cuts.Zip(cuts.Tail).Strict()
               from validBins in Fault.Unless(!bins.IsEmpty && cuts.ForAll(float.IsFinite) && bins.ForAll(static bin => bin.First < bin.Second), SkiaReason.Order, cuts)
               let accounted = HistogramSummary.Measure(transformed, weights, cuts, mode)
               let width = (double)cuts[1] - cuts[0]
               let uniform = bins.ForAll(bin => Precision.AlmostEqualRelative((double)bin.Second - bin.First, width))
               let start = cuts[0] + width / 2d
               let domain = uniform ? AxisRange.Validated((float)start, (float)(start + width * int.Max(1, bins.Count - 1))).ToOption() : None
               let figure = domain.Map<Figure>(range => new Figure.Bars(range, Samples.Owned([.. accounted.Bins.Map(static bin => (float)bin.Weight)])))
                   .IfNone(() => new Figure.Path([new(cuts[0], 0f), .. accounted.Bins.Bind(static bin => Seq(new Vector2(bin.Low, (float)bin.Weight), new Vector2(bin.High, (float)bin.Weight))),
                       new(cuts[^1], 0f)]) { Closed = true })
               select new Series(key, label, figure) { HistogramInfo = accounted };
    }

    public static Fin<Series> Density(Key key, string label, Samples samples, Option<Factor> bandwidth = default, Option<AxisRange> domain = default, int count = 256,
        Option<Func<double, double>> kernel = default)
        => from _ in (Fault.Unless(count > 1, SkiaReason.Range, count),
            Fault.Unless(samples.FiniteCount > 0, SkiaReason.Missing, samples.Values.Length)).Apply(static (_, _) => unit).As()
           let ordered = samples.Ordered
           from smoothing in bandwidth.Match(Some: static held => held, None: () => {
               double deviation = ArrayStatistics.StandardDeviation(ordered);
               double robust = double.MinNumber(deviation, SortedArrayStatistics.InterquartileRange(ordered) / 1.34d);
               double spread = (robust, deviation, Math.Abs(ordered[0])) switch {
                   ( > 0d, _, _) => robust,
                   (_, > 0d, _) => deviation,
                   (_, _, > 0d and var value) => value,
                   _ => 1d,
               };
               return Factor.Validated((float)(0.9d * spread * Math.Pow(ordered.Length, -0.2d)));
           })
           let width = (float)smoothing
           from across in domain.Match(Some: static held => held, None: () => AxisRange.Validated((float)(ordered[0] - Tail * width), (float)(ordered[^1] + Tail * width)))
           let estimate = kernel.Match<Func<double, float>>(
               Some: weigh => at => (float)KernelDensity.Estimate(at, width, ordered, weigh),
               None: () => at => (float)Estimated(ordered, at, width))
           let samplesAt = new Samples(Generate.LinearSpacedMap(count, across.From, across.To, estimate))
           select new Series(key, label, new Figure.Curve(across, samplesAt) {
               Fill = new Floor.Baseline(0f),
               Interpolation = Interpolation.Monotone,
           });

    public static Fin<Series> Regression(Key key, string label, Seq<Vector2> points, int order) {
        Seq<Vector2> placed = points.Filter(Figure.Placeable).Strict();
        return from _ in Fault.Unless(order >= 0 && placed.Map(static point => point.X).Distinct().Skip(order).Any(), SkiaReason.Range, (order, points.Count))
               from domain in Reach.Of([.. placed.Map(static point => point.X)]).Range.ToFin(Fault.Of(SkiaReason.Missing, points.Count))
               let fit = Fit.PolynomialFunc([.. placed.Map(point => Centered(domain, point.X))], [.. placed.Map(static point => (double)point.Y)], order)
               select new Series(key, label, new Figure.Graph(domain, at => (float)fit(Centered(domain, at))));
    }

    public static Series Arranged(Arranged arranged, string label) => new(arranged.Key, label, arranged.Figure) { Value = (double)arranged.Weight, LabelAt = arranged.At };

    private static double Centered(AxisRange domain, float at) => 2d * ((double)at - domain.From) / ((double)domain.To - domain.From) - 1d;

    private static int Bound(double[] ordered, double edge, bool upper) {
        (int low, int high) = (0, ordered.Length);
        while (low < high) {
            int middle = low + ((high - low) >> 1);
            (low, high) = (upper ? ordered[middle] <= edge : ordered[middle] < edge) ? (middle + 1, high) : (low, middle);
        }

        return low;
    }

    private static double Estimated(double[] ordered, double at, double bandwidth) {
        double reach = s_gaussianSupport * bandwidth;
        int start = Bound(ordered, at - reach, upper: false);
        int length = Bound(ordered, at + reach, upper: true) - start;
        return length switch {
            0 => 0d,
            _ => KernelDensity.EstimateGaussian(at, bandwidth, new ArraySegment<double>(ordered, start, length)) * length / ordered.Length,
        };
    }
}

[SmartEnum]
public sealed partial class HiddenSeriesPolicy {
    public static readonly HiddenSeriesPolicy Collapse = new();
    public static readonly HiddenSeriesPolicy Reserve = new() { ReservesLayout = true };
    public static readonly HiddenSeriesPolicy Mute = new() { ReservesLayout = true, DrawsMuted = true };

    [IgnoreMember]
    public bool ReservesLayout { get; init; }

    [IgnoreMember]
    public bool DrawsMuted { get; init; }
}

[SmartEnum]
public sealed partial class Stacking {
    public static readonly Stacking Overlap = new(static (series, _) => series);
    public static readonly Stacking Stacked = new(static (series, _) => Summed(series, normalized: false));
    public static readonly Stacking Grouped = new(static (series, plane) => {
        float widest = series.Choose(static held => held.Figure is Figure.Bars bars ? Some((float)bars.Width) : None).Max(0f);
        return series.Map(static (held, index) => (Series: held, Index: index)).Traverse(held => held.Series.Figure switch {
            Figure.Bars bars => from width in Fraction.Validated((float)bars.Width / series.Count)
                                let offset = ((held.Index + 0.5f) / series.Count - 0.5f) * widest * plane.Bandwidth * (float)bars.Values.Slot(bars.Domain)
                                from domain in AxisRange.Validated(bars.Domain.From + offset, bars.Domain.To + offset)
                                select held.Series with { Figure = bars with { Domain = domain, Width = width } },
            Figure.Path or Figure.Region or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Points
                or Figure.Box or Figure.Field or Figure.Label => Fault.Of(SkiaReason.Range, held.Series.Key, held.Index),
        }).As();
    });
    public static readonly Stacking Normalized = new(static (series, _) => Summed(series, normalized: true));

    [UseDelegateFromConstructor]
    internal partial Fin<Seq<Series>> Arranged(Seq<Series> series, PlotPlane plane);

    private static Fin<Seq<Series>> Summed(Seq<Series> series, bool normalized)
        => from layers in series.Traverse(Layered).As()
           from _ in Fault.Unless(layers.ForAll(layer => layer.Domain == layers[0].Domain && layer.Values.Length == layers[0].Values.Length), SkiaReason.Range,
               layers.Map(static layer => (layer.Domain, layer.Values.Length)))
           select Stack(series, layers, normalized);

    private static Seq<Series> Stack(Seq<Series> series, Seq<(AxisRange Domain, ReadOnlyMemory<float> Values, Func<Samples, Samples, Figure> Rebuilt)> layers, bool normalized) {
        int length = layers.Head.Map(static layer => layer.Values.Length).IfNone(0);
        using SpanOwner<double> positive = SpanOwner<double>.Allocate(length);
        using SpanOwner<double> negative = SpanOwner<double>.Allocate(length);
        Span<double> above = positive.Span;
        Span<double> below = negative.Span;
        above.Clear();
        below.Clear();
        double[] totals = new double[normalized ? length : 0];
        if (normalized) foreach (ReadOnlyMemory<float> samples in layers.Map(static layer => layer.Values)) {
            ReadOnlySpan<float> values = samples.Span;
            for (int index = 0; index < values.Length; index++)
                if (float.IsFinite(values[index])) totals[index] += Math.Abs((double)values[index]);
        }

        Series[] stacked = new Series[series.Count];
        foreach ((int row, Series held) in series.Index()) {
            (float[] lower, float[] upper) = (new float[length], new float[length]);
            ReadOnlySpan<float> values = layers[row].Values.Span;
            for (int index = 0; index < values.Length; index++) {
                float value = values[index];
                ref double level = ref (value < 0f ? ref below[index] : ref above[index]);
                double share = normalized && totals[index] > 0d ? totals[index] : 1d;
                lower[index] = (float)(level / share);
                upper[index] = float.IsFinite(value) ? (float)((level += value) / share) : value;
            }

            stacked[row] = held with { Figure = layers[row].Rebuilt(Samples.Owned(lower), Samples.Owned(upper)) };
        }

        return toSeq(stacked);
    }

    private static Fin<(AxisRange Domain, ReadOnlyMemory<float> Values, Func<Samples, Samples, Figure> Rebuilt)> Layered(Series series)
        => series.Figure switch {
            Figure.Curve curve => (curve.Domain, curve.Samples.Values, (baseline, upper) => curve
                with { Samples = upper, Fill = curve.Fill.Map(_ => (Floor)new Floor.Lower(baseline)) }),
            Figure.Bars bars => (bars.Domain, bars.Values.Values, (baseline, upper) => bars with { Values = upper, Floor = new Floor.Lower(baseline) }),
            Figure.Path or Figure.Region or Figure.Graph or Figure.Grid or Figure.Points or Figure.Box or Figure.Field or Figure.Label => Fault.Of(SkiaReason.Range, series.Key),
        };
}
