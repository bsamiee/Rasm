using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using MathNet.Numerics.Statistics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rasm.UI.Styling;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Series(Key Key, string Label, Figure Figure) {
    private const double Deviations = 9d;
    private const double Tail = 3d;

    public Series(string label, Figure figure) : this(new Key.Named(label), label, figure) { }

    public Option<StyleRole> Role { get; init; }
    public Option<ColorValue> Color { get; init; }
    public Option<double> Value { get; init; }
    public Option<Vector2> LabelAt { get; init; }

    public static Fin<Series> Histogram(Key key, string label, Samples samples, Option<Seq<float>> edges = default)
        => from cuts in edges.Match(
               Some: static stated => stated,
               None: () => Fault.Unless(samples.Ordered.Length > 0, UIReason.Missing, samples.Values.Length).Map(_ => samples.Reach.Cuts(1f / (float)(Math.Log2(samples.Ordered.Length) + 1d))))
           let bins = cuts.Zip(cuts.Skip(1)).Strict()
           from _ in Fault.Unless(!bins.IsEmpty && cuts.ForAll(float.IsFinite) && bins.ForAll(static bin => bin.First < bin.Second), UIReason.Order, cuts)
           let ranks = MathF.BitDecrement(cuts[0]).Cons(cuts.Tail).Map(edge => Rank(samples.Ordered, edge)).Strict()
           let counts = ranks.Zip(ranks.Tail, static (low, high) => (float)(high - low)).Strict()
           let width = cuts[1] - cuts[0]
           from figure in bins.ForAll(bin => Precision.AlmostEqualRelative(bin.Second - bin.First, width))
               ? AxisRange.Validated(cuts[0] + width / 2f, cuts[0] + width / 2f + width * int.Max(1, counts.Count - 1)).Map(domain => (Figure)new Figure.Bars(domain, new Samples(counts.ToArray())))
               : new Figure.Path(new Vector2(cuts[0], 0f).Cons(bins.Zip(counts, static (bin, count) => Seq(new Vector2(bin.First, count), new Vector2(bin.Second, count))).Bind(static step => step))
                   .Add(new Vector2(cuts[cuts.Count - 1], 0f))) { Closed = true }
           select new Series(key, label, figure);

    public static Fin<Series> Density(Key key, string label, Samples samples, Option<Factor> bandwidth = default, Option<AxisRange> domain = default, int count = 256)
        => from _ in (Fault.Unless(count > 1, UIReason.Range, count), Fault.Unless(samples.Ordered.Length > 0, UIReason.Missing, samples.Values.Length)).Apply(static (_, _) => unit).As()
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
           from across in domain.Match(Some: static held => held, None: () => AxisRange.Validated((float)(ordered[0] - Tail * (float)smoothing), (float)(ordered[^1] + Tail * (float)smoothing)))
           select new Series(key, label, new Figure.Curve(across, new Samples(Generate.LinearSpacedMap(count, across.From, across.To, at => (float)Estimated(ordered, at, (float)smoothing)))) {
               Fill = new Floor.Baseline(0f),
               Interpolation = Interpolation.Monotone,
           });

    public static Fin<Series> Regression(Key key, string label, Seq<Vector2> points, int order) {
        Seq<Vector2> placed = points.Filter(Figure.Placeable).Strict();
        return from _ in Fault.Unless(order >= 0 && placed.Map(static point => point.X).Distinct().Skip(order).Any(), UIReason.Range, (order, points.Count))
               from domain in Reach.Of([.. placed.Map(static point => point.X)]).Range.ToFin(Fault.Of(UIReason.Missing, points.Count))
               let fit = Fit.PolynomialFunc([.. placed.Map(point => Centered(domain, point.X))], [.. placed.Map(static point => (double)point.Y)], order)
               select new Series(key, label, new Figure.Graph(domain, at => (float)fit(Centered(domain, at))));
    }

    public static Series Arranged(Arranged arranged, string label) => new(arranged.Key, label, arranged.Figure) { Value = (double)arranged.Weight, LabelAt = arranged.At };

    private static double Centered(AxisRange domain, float at) => 2d * ((double)at - domain.Mid) / domain.Span;

    private static int Rank(double[] ordered, double highest)
        => System.Array.BinarySearch(ordered, Math.BitIncrement(highest)) switch {
            < 0 and var gap => ~gap,
            var match => ~System.Array.BinarySearch(ordered, Math.BitDecrement(ordered[match])),
        };

    private static double Estimated(double[] ordered, double at, double bandwidth) {
        ReadOnlySpan<double> near = ordered.AsSpan(Rank(ordered, at - Deviations * bandwidth)..Rank(ordered, at + Deviations * bandwidth));
        using SpanOwner<double> weights = SpanOwner<double>.Allocate(near.Length);
        TensorPrimitives.Subtract(near, at, weights.Span);
        TensorPrimitives.Multiply(weights.Span, weights.Span, weights.Span);
        TensorPrimitives.Multiply(weights.Span, -0.5d / (bandwidth * bandwidth), weights.Span);
        TensorPrimitives.Exp(weights.Span, weights.Span);
        return TensorPrimitives.Sum(weights.Span) * Constants.InvSqrt2Pi / (ordered.Length * bandwidth);
    }
}

[SmartEnum]
public sealed partial class Stacking {
    public static readonly Stacking Overlap = new(static (series, _) => series);
    public static readonly Stacking Stacked = new(static (series, _) => Summed(series, static _ => 1f));
    public static readonly Stacking Grouped = new(Dodged);
    public static readonly Stacking Normalized = new(static (series, _) => Summed(series, static total => total switch {
        0f => 1f,
        _ => total,
    }));

    [UseDelegateFromConstructor]
    internal partial Fin<Seq<Series>> Arranged(Seq<Series> series, PlotPlane plane);

    private static Fin<Seq<Series>> Summed(Seq<Series> series, Func<float, float> whole)
        => from layers in series.Traverse(static held => Layered(held)).As()
           from _ in Fault.Unless(layers.ForAll(layer => layer.Domain == layers[0].Domain && layer.Values.Length == layers[0].Values.Length), UIReason.Range,
               layers.Map(static layer => (layer.Domain, layer.Values.Length)))
           let length = layers.Head.Map(static layer => layer.Values.Length).IfNone(0)
           let stack = layers.Fold(new Stack(new float[length], new float[length], []), static (held, layer) => held.Raised(layer.Values))
           let wholes = (float[])[.. stack.Above.Zip(stack.Below, (above, below) => whole(above - below))]
           select series.Map((held, index) => held with { Figure = layers[index].Rebuilt(Shared(stack.Bounds[index].Lower, wholes), Shared(stack.Bounds[index].Upper, wholes)) });

    private static Fin<(AxisRange Domain, ReadOnlyMemory<float> Values, Func<Samples, Samples, Figure> Rebuilt)> Layered(Series series)
        => series.Figure switch {
            Figure.Curve curve => (curve.Domain, curve.Samples.Values, (baseline, upper) => (curve with { Samples = upper, Fill = curve.Fill.Map(_ => (Floor)new Floor.Lower(baseline)) })),
            Figure.Bars bars => (bars.Domain, bars.Values.Values, (baseline, upper) => (bars with { Values = upper, Floor = new Floor.Lower(baseline) })),
            Figure.Path or Figure.Region or Figure.Graph or Figure.Grid or Figure.Points or Figure.Box or Figure.Field or Figure.Label => Fault.Of(UIReason.Range, series.Key),
        };

    private static Samples Shared(float[] bounds, float[] wholes) {
        float[] shares = new float[bounds.Length];
        TensorPrimitives.Divide(bounds, wholes, shares);
        return new Samples(shares);
    }

    private static Fin<Seq<Series>> Dodged(Seq<Series> series, PlotPlane plane)
        => series.Map(static (held, index) => (Series: held, Index: index)).Traverse(held => held.Series.Figure switch {
            Figure.Bars bars => from width in Fraction.Validated((float)bars.Width / series.Count)
                                let offset = ((held.Index + 0.5f) / series.Count - 0.5f) * (float)bars.Width * plane.Bandwidth * (float)bars.Values.Slot(bars.Domain)
                                from domain in AxisRange.Validated(bars.Domain.From + offset, bars.Domain.To + offset)
                                select held.Series with { Figure = bars with { Domain = domain, Width = width } },
            Figure.Path or Figure.Region or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Points or Figure.Box or Figure.Field or Figure.Label => Fault.Of(UIReason.Range, held.Series.Key, held.Index),
        }).As();

    private sealed record Stack(float[] Above, float[] Below, Seq<(float[] Lower, float[] Upper)> Bounds) {
        internal Stack Raised(ReadOnlyMemory<float> values) {
            float[] lower = [.. Enumerable.Range(0, values.Length).Select(i => values.Span[i] < 0f ? Below[i] : Above[i])];
            (float[] upper, float[] above, float[] below) = (new float[lower.Length], new float[lower.Length], new float[lower.Length]);
            TensorPrimitives.Add(lower, values.Span, upper);
            TensorPrimitives.MaxNumber(Above, upper, above);
            TensorPrimitives.MinNumber(Below, upper, below);
            return new Stack(above, below, Bounds.Add((lower, upper)));
        }
    }
}
