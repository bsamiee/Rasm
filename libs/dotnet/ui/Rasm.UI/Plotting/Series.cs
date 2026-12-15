using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using MathNet.Numerics.Statistics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SuperLinq;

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
        => edges.Match(Some: static stated => Fin.Succ(stated), None: () => Sturges(samples)).Bind(cuts => Binned(samples, [.. cuts])).Map(figure => new Series(key, label, figure));

    public static Fin<Series> Density(Key key, string label, Samples samples, Option<Factor> bandwidth = default, Option<AxisRange> domain = default, int count = 256)
        => from _ in (Fault.Unless(count > 1, UIReason.Range, count), Fault.Unless(samples.Extent.IsSome, UIReason.Missing, samples.Values.Length)).Apply(static (_, _) => unit).As()
           let ordered = Ordered(samples)
           from smoothing in bandwidth.Match(Some: static held => held, None: () => Factor.Validated((float)Smoothing(ordered)))
           from across in domain.Match(Some: static held => held, None: () => AxisRange.Validated((float)(ordered[0] - Tail * (float)smoothing), (float)(ordered[^1] + Tail * (float)smoothing)))
           select new Series(key, label, new Figure.Curve(across, new Samples(Generate.LinearSpacedMap(count, across.From, across.To, at => (float)Estimated(ordered, at, (float)smoothing)))) {
               Fill = new Floor.Baseline(0f),
               Interpolation = Interpolation.Monotone,
           });

    public static Fin<Series> Regression(Key key, string label, Seq<Vector2> points, int order)
        => Fitted(key, label, points.Filter(static point => float.IsFinite(point.X) && float.IsFinite(point.Y)).Strict(), order, points.Count);

    public static Series Arranged(Arranged arranged, string label) => new(arranged.Key, label, arranged.Figure) { Value = (double)arranged.Weight, LabelAt = arranged.At };

    private static Fin<Series> Fitted(Key key, string label, Seq<Vector2> placed, int order, int count)
        => from _ in Fault.Unless(order >= 0 && placed.Map(static point => point.X).Distinct().Skip(order).Any(), UIReason.Range, (order, count))
           from domain in Reach.Of([.. placed.Map(static point => point.X)]).Range.ToFin(Fault.Of(UIReason.Missing, count))
           let fit = Fit.PolynomialFunc([.. placed.Map(point => Centered(domain, point.X))], [.. placed.Map(static point => (double)point.Y)], order)
           select new Series(key, label, new Figure.Graph(domain, at => (float)fit(Centered(domain, at))));

    private static Fin<Seq<float>> Sturges(Samples samples)
        => Fault.Unless(samples.Extent.IsSome, UIReason.Missing, samples.Values.Length).Map(_ => samples.Reach.Cuts(1f / (float)(Math.Log2(samples.Values.Length) + 1d)));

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
        return TensorPrimitives.Sum(weights.Span) * Constants.InvSqrt2Pi / (ordered.Length * bandwidth);
    }

    private static Fin<Figure> Binned(Samples samples, float[] edges)
        => Fault.Unless(edges.Length > 1 && edges.All(float.IsFinite) && edges.Zip(edges.Skip(1)).All(static bin => bin.First < bin.Second), UIReason.Order, toSeq(edges))
            .Bind(_ => Counted(edges, [.. Ranks(Ordered(samples), edges).Window(2, static pair => (float)(pair[1] - pair[0]))], edges[1] - edges[0]));

    private static int[] Ranks(double[] ordered, float[] edges) => [Rank(ordered, MathF.BitDecrement(edges[0])), .. edges.Skip(1).Select(edge => Rank(ordered, edge))];

    private static Fin<Figure> Counted(float[] edges, float[] counts, float width)
        => edges.Zip(edges.Skip(1)).All(bin => Precision.AlmostEqualRelative(bin.Second - bin.First, width))
            ? AxisRange.Validated(edges[0] + width / 2f, edges[0] + width / 2f + width * int.Max(1, counts.Length - 1)).Map(domain => (Figure)new Figure.Bars(domain, new Samples(counts)))
            : new Figure.Path([
                new Vector2(edges[0], 0f),
                .. counts.SelectMany((count, bin) => (Vector2[])[new(edges[bin], count), new(edges[bin + 1], count)]),
                new Vector2(edges[^1], 0f),
            ]) { Closed = true };
}
