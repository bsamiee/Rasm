using System.Numerics;
using System.Numerics.Tensors;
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
               Some: static stated => stated.Strict(),
               None: () => Fault.Unless(samples.Ordered.Length > 0, UIReason.Missing, samples.Values.Length)
                   .Map(_ => samples.Reach.Cuts(1f / (float)(Math.Log2(samples.Ordered.Length) + 1d))))
           let bins = cuts.Zip(cuts.Skip(1)).Strict()
           from _ in Fault.Unless(!bins.IsEmpty && cuts.ForAll(float.IsFinite) && bins.ForAll(static bin => bin.First < bin.Second), UIReason.Order, cuts)
           let ranks = double.BitDecrement(cuts[0]).Cons(cuts.Tail.Map(static edge => (double)edge))
               .Map(edge => Rank(samples.Ordered, edge)).Strict()
           let counts = ranks.Zip(ranks.Tail, static (low, high) => (float)(high - low)).Strict()
           let width = cuts[1] - cuts[0]
           from figure in bins.ForAll(bin => Precision.AlmostEqualRelative(bin.Second - bin.First, width))
               ? AxisRange.Validated(cuts[0] + width / 2f, cuts[0] + width / 2f + width * int.Max(1, counts.Count - 1))
                   .Map(domain => (Figure)new Figure.Bars(domain, new Samples(counts.ToArray())))
               : new Figure.Path(new Vector2(cuts[0], 0f).Cons(bins.Zip(counts, static (bin, count) => Seq(new Vector2(bin.First, count), new Vector2(bin.Second, count)))
                   .Flatten()).Add(new Vector2(cuts[cuts.Count - 1], 0f))) { Closed = true }
           select new Series(key, label, figure);

    public static Fin<Series> Density(Key key, string label, Samples samples, Option<Factor> bandwidth = default, Option<AxisRange> domain = default, int count = 256,
        Option<Func<double, double>> kernel = default)
        => from _ in (Fault.Unless(count > 1, UIReason.Range, count),
            Fault.Unless(samples.Ordered.Length > 0, UIReason.Missing, samples.Values.Length)).Apply(static (_, _) => unit).As()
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
        return from _ in Fault.Unless(order >= 0 && placed.Map(static point => point.X).Distinct().Skip(order).Any(), UIReason.Range, (order, points.Count))
               from domain in Reach.Of([.. placed.Map(static point => point.X)]).Range.ToFin(Fault.Of(UIReason.Missing, points.Count))
               let fit = Fit.PolynomialFunc([.. placed.Map(point => Centered(domain, point.X))], [.. placed.Map(static point => (double)point.Y)], order)
               select new Series(key, label, new Figure.Graph(domain, at => (float)fit(Centered(domain, at))));
    }

    public static Series Arranged(Arranged arranged, string label) => new(arranged.Key, label, arranged.Figure) { Value = (double)arranged.Weight, LabelAt = arranged.At };

    private static double Centered(AxisRange domain, float at) => 2d * ((double)at - domain.Mid) / domain.Span;

    private static int Rank(double[] ordered, double edge) => ordered.Length is 0 ? 0 : (int)double.Round(ordered.Length * SortedArrayStatistics.EmpiricalCDF(ordered, edge), MidpointRounding.ToEven);

    private static double Estimated(double[] ordered, double at, double bandwidth) {
        int start = Rank(ordered, at - Deviations * bandwidth);
        int length = Rank(ordered, at + Deviations * bandwidth) - start;
        return length switch {
            0 => 0d,
            _ => KernelDensity.EstimateGaussian(at, bandwidth, new ArraySegment<double>(ordered, start, length)) * length / ordered.Length,
        };
    }
}

[SmartEnum]
public sealed partial class Stacking {
    public static readonly Stacking Overlap = new(static (series, _) => series);
    public static readonly Stacking Stacked = new(static (series, _) => Summed(series, static (_, _) => None));
    public static readonly Stacking Grouped = new(static (series, plane) => {
        float widest = series.Choose(static held => held.Figure is Figure.Bars bars ? Some((float)bars.Width) : None).Max(0f);
        return series.Map(static (held, index) => (Series: held, Index: index)).Traverse(held => held.Series.Figure switch {
            Figure.Bars bars => from width in Fraction.Validated((float)bars.Width / series.Count)
                                let offset = ((held.Index + 0.5f) / series.Count - 0.5f) * widest * plane.Bandwidth * (float)bars.Values.Slot(bars.Domain)
                                from domain in AxisRange.Validated(bars.Domain.From + offset, bars.Domain.To + offset)
                                select held.Series with { Figure = bars with { Domain = domain, Width = width } },
            Figure.Path or Figure.Region or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Points
                or Figure.Box or Figure.Field or Figure.Label => Fault.Of(UIReason.Range, held.Series.Key, held.Index),
        }).As();
    });
    public static readonly Stacking Normalized = new(static (series, _) => Summed(series, static (above, below) =>
        Some<float[]>([.. above.Zip(below, static (one, two) => (one - two) switch { 0f => 1f, var total => total })])));

    [UseDelegateFromConstructor]
    internal partial Fin<Seq<Series>> Arranged(Seq<Series> series, PlotPlane plane);

    private static Fin<Seq<Series>> Summed(Seq<Series> series, Func<float[], float[], Option<float[]>> totals)
        => from layers in series.Traverse(static held => Layered(held)).As()
           from _ in Fault.Unless(layers.ForAll(layer => layer.Domain == layers[0].Domain && layer.Values.Length == layers[0].Values.Length), UIReason.Range,
               layers.Map(static layer => (layer.Domain, layer.Values.Length)))
           let length = layers.Head.Map(static layer => layer.Values.Length).IfNone(0)
           let stack = layers.Fold((Above: new float[length], Below: new float[length], Bounds: Seq<(float[] Lower, float[] Upper)>()), static (held, layer) => {
               float[] lower = [.. Enumerable.Range(0, layer.Values.Length).Select(i => layer.Values.Span[i] < 0f ? held.Below[i] : held.Above[i])];
               (float[] upper, float[] above, float[] below) = (new float[lower.Length], new float[lower.Length], new float[lower.Length]);
               TensorPrimitives.Add(lower, layer.Values.Span, upper);
               TensorPrimitives.MaxNumber(held.Above, upper, above);
               TensorPrimitives.MinNumber(held.Below, upper, below);
               return (Above: above, Below: below, Bounds: held.Bounds.Add((lower, upper)));
           })
           let wholes = totals(stack.Above, stack.Below)
           select series.Map((held, index) => held with { Figure = layers[index].Rebuilt(Shared(stack.Bounds[index].Lower, wholes), Shared(stack.Bounds[index].Upper, wholes)) });

    private static Fin<(AxisRange Domain, ReadOnlyMemory<float> Values, Func<Samples, Samples, Figure> Rebuilt)> Layered(Series series)
        => series.Figure switch {
            Figure.Curve curve => (curve.Domain, curve.Samples.Values, (baseline, upper) => curve
                with { Samples = upper, Fill = curve.Fill.Map(_ => (Floor)new Floor.Lower(baseline)) }),
            Figure.Bars bars => (bars.Domain, bars.Values.Values, (baseline, upper) => bars with { Values = upper, Floor = new Floor.Lower(baseline) }),
            Figure.Path or Figure.Region or Figure.Graph or Figure.Grid or Figure.Points or Figure.Box or Figure.Field or Figure.Label => Fault.Of(UIReason.Range, series.Key),
        };

    private static Samples Shared(float[] bounds, Option<float[]> wholes)
        => new(wholes.Map(totals => {
            float[] shares = new float[bounds.Length];
            TensorPrimitives.Divide(bounds, totals, shares);
            return shares;
        }).IfNone(bounds));

}
