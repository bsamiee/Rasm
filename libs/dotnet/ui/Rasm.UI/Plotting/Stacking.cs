using System.Numerics.Tensors;
using Rasm.UI.Editing.Values;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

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
           from aligned in Fault.Unless(layers.ForAll(layer => layer.Domain == layers[0].Domain && layer.Values.Length == layers[0].Values.Length), UIReason.Range,
               layers.Map(static layer => (layer.Domain, layer.Values.Length)))
           let empty = new float[layers.Head.Map(static layer => layer.Values.Length).IfNone(0)]
           let sums = layers.Fold((Above: empty, Below: empty, Bounds: Seq<(float[] Lower, float[] Upper)>()), static (held, layer) => Bounded(held, Lowered(held.Above, held.Below, layer.Values), layer.Values))
           let wholes = (float[])[.. sums.Above.Zip(sums.Below, (above, below) => whole(above - below))]
           select series.Map((held, index) => held with { Figure = layers[index].Rebuilt(Shared(sums.Bounds[index].Lower, wholes), Shared(sums.Bounds[index].Upper, wholes)) });

    private static Fin<(AxisRange Domain, ReadOnlyMemory<float> Values, Func<Samples, Samples, Figure> Rebuilt)> Layered(Series series)
        => series.Figure switch {
            Figure.Curve curve => (curve.Domain, curve.Samples.Values, (Samples baseline, Samples upper) => (Figure)(curve with { Samples = upper, Fill = curve.Fill.Map(_ => (Floor)new Floor.Lower(baseline)) })),
            Figure.Bars bars => (bars.Domain, bars.Values.Values, (Samples baseline, Samples upper) => (Figure)(bars with { Values = upper, Floor = new Floor.Lower(baseline) })),
            Figure.Path or Figure.Region or Figure.Graph or Figure.Grid or Figure.Points or Figure.Box or Figure.Field or Figure.Label => Fault.Of(UIReason.Range, series.Key),
        };

    private static float[] Lowered(float[] above, float[] below, ReadOnlyMemory<float> values) => [.. above.Zip(below, values.ToArray()).Select(static at => at.Third < 0f ? at.Second : at.First)];

    private static (float[] Above, float[] Below, Seq<(float[] Lower, float[] Upper)> Bounds) Bounded((float[] Above, float[] Below, Seq<(float[] Lower, float[] Upper)> Bounds) held, float[] lower,
        ReadOnlyMemory<float> values)
        => Added(held, lower, Raised(lower, values));

    private static (float[] Above, float[] Below, Seq<(float[] Lower, float[] Upper)> Bounds) Added((float[] Above, float[] Below, Seq<(float[] Lower, float[] Upper)> Bounds) held, float[] lower,
        float[] upper)
        => (Settled(held.Above, upper, float.Max), Settled(held.Below, upper, float.Min), held.Bounds.Add((lower, upper)));

    private static float[] Raised(float[] lower, ReadOnlyMemory<float> values) {
        float[] upper = new float[lower.Length];
        TensorPrimitives.Add(lower, values.Span, upper);
        return upper;
    }

    private static float[] Settled(float[] sums, float[] next, Func<float, float, float> farther) => [.. sums.Zip(next, (sum, to) => float.IsFinite(to) ? farther(sum, to) : sum)];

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
}
