using System.Numerics;
using MathNet.Numerics;
using Rasm.Editing.Quantities;
using Rasm.Skia.Figures;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record HistogramBin(float Low, float High, double Weight, int Count);

public sealed record Histogram {
    public Scale Scale { get; }
    public Seq<HistogramBin> Bins { get; }
    public (double Weight, int Count) Underflow { get; }
    public (double Weight, int Count) Overflow { get; }
    public (double Weight, int Count) Invalid { get; }

    private Histogram(Scale scale, Seq<float> edges, (double Weight, int Count)[] totals)
        => (Scale, Bins, Underflow, Overflow, Invalid) = (
            scale,
            edges.Zip(edges.Tail).Map((bin, index) => new HistogramBin(bin.First, bin.Second, totals[index + 1].Weight, totals[index + 1].Count)).Strict(),
            totals[0], totals[^2], totals[^1]);

    public int InRangeCount => Bins.Sum(static bin => bin.Count);
    public double InRangeWeight => Bins.Sum(static bin => bin.Weight);
    public int TotalCount => InRangeCount + Underflow.Count + Overflow.Count + Invalid.Count;

    // --- [BINNING]

    public static Fin<Histogram> Of(Samples values, Option<Scale> scale = default, Option<Seq<float>> edges = default, Option<Samples> weights = default) {
        Scale held = scale.IfNone(Scale.Free);
        return from _ in Fault.Unless(weights.ForAll(mass => mass.Items.Length == values.Items.Length), ChartReason.Uneven, values.Items.Length)
               from cuts in edges.Match(Some: static stated => stated.Map(static edge => edge + 0f).Strict(), None: () => Cut(values, held))
               from ordered in Fault.Unless(cuts.Count > 1 && cuts.ForAll(float.IsFinite) && cuts.Zip(cuts.Tail).ForAll(static bin => bin.First < bin.Second), ChartReason.Order, cuts)
               select new Histogram(held, cuts, Counted(values, weights, [.. cuts], held.Curve));
    }

    private static Fin<Seq<float>> Cut(Samples values, Scale scale) {
        double start = scale.Curve.Warped(scale.Origin) is var warped && double.IsFinite(warped) ? warped : 0d;
        float[] places = [.. values.Items.Select(value => (float)(scale.Curve.Warped(value) - start)).Where(float.IsFinite)];
        return Fault.Unless(places.Length > 0, ChartReason.Empty, values.Items.Length)
            .Map(_ => DataExtent.Of(places).Breaks(1f / (float)(Math.Log2(places.Length) + 1d)).Map(place => (float)scale.Curve.Unwarped(place + start) + 0f).Strict());
    }

    private static (double Weight, int Count)[] Counted(Samples values, Option<Samples> weights, float[] edges, ScaleCurve curve) {
        ReadOnlySpan<float> items = values.Items.AsSpan();
        ReadOnlySpan<float> mass = weights.Map(static held => held.Items).IfNone([]).AsSpan();
        (double Weight, int Count)[] totals = new (double Weight, int Count)[edges.Length + 2];
        for (int index = 0; index < items.Length; index++) {
            float item = items[index];
            float weight = mass.IsEmpty ? 1f : mass[index];
            bool weighs = weight is >= 0f and < float.PositiveInfinity;
            int slot = weighs && double.IsFinite(curve.Warped(item))
                ? edges.AsSpan().BinarySearch(item) switch { < 0 and var next => ~next, var exact => int.Max(1, exact) }
                : edges.Length + 1;
            totals[slot] = (totals[slot].Weight + (weighs ? weight : 0d), totals[slot].Count + 1);
        }

        return totals;
    }

    // --- [DRAWING]

    public Figure Figure {
        get {
            double width = (double)Bins[0].High - Bins[0].Low;
            double start = Bins[0].Low + width / 2d;
            return Some(Bins).Filter(bins => bins.ForAll(bin => Precision.AlmostEqualRelative((double)bin.High - bin.Low, width)))
                .Bind(bins => AxisRange.Validated((float)start, (float)(start + width * int.Max(1, bins.Count - 1))).ToOption())
                .Map<Figure>(centers => new Figure.Bars(centers, Samples.Immutable([.. Bins.Map(static bin => (float)bin.Weight)])))
                .IfNone(() => new Figure.Path([
                    new(Bins[0].Low, 0f),
                    .. Bins.Bind(static bin => Seq(new Vector2(bin.Low, (float)bin.Weight), new Vector2(bin.High, (float)bin.Weight))),
                    new(Bins[^1].High, 0f),
                ]) { Closed = true });
        }
    }
}
