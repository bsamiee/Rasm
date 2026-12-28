using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Stacking {
    public static readonly Stacking Overlap = new(static (series, _) => series);
    public static readonly Stacking Stacked = new(static (series, _) => Summed(series, normalized: false));
    public static readonly Stacking Grouped = new(static (series, across) => {
        float widest = series.Choose(static held => held.Plotted.Bind(static figure => figure is Figure.Bars bars ? Some((float)bars.Width) : None)).Max(0f);
        return series.Map(static (held, index) => (Series: held, Index: index)).Traverse(held => held.Series.Plotted.Bind(static figure => figure is Figure.Bars bars ? Some(bars) : None)
            .ToFin(Fault.Of(ChartReason.Unstackable, held.Series.Name, held.Index))
            .Bind(bars => from width in Fraction.Validated((float)bars.Width / series.Count)
                          let offset = ((held.Index + 0.5f) / series.Count - 0.5f) * widest * across.Bandwidth * (float)bars.Values.Slot(bars.Domain)
                          from domain in AxisRange.Validated(bars.Domain.From + offset, bars.Domain.To + offset)
                          select held.Series.Replotted(bars with { Domain = domain, Width = width }))).As();
    });
    public static readonly Stacking Normalized = new(static (series, _) => Summed(series, normalized: true));

    [UseDelegateFromConstructor]
    internal partial Fin<Seq<Series>> Arranged(Seq<Series> series, Axis across);

    private static Fin<Seq<Series>> Summed(Seq<Series> series, bool normalized)
        => from layers in series.Traverse(Layered).As()
           from _ in Fault.Unless(layers.ForAll(layer => layer.Domain == layers[0].Domain && layer.Values.Length == layers[0].Values.Length), ChartReason.Uneven,
               layers.Map(static layer => (layer.Domain, layer.Values.Length)))
           select Stack(series, layers, normalized);

    private static Seq<Series> Stack(Seq<Series> series, Seq<(AxisRange Domain, ReadOnlyMemory<float> Values, Func<Samples, Samples, Figure> Rebuilt)> layers, bool normalized) {
        int length = layers.Head.Map(static layer => layer.Values.Length).IfNone(0);
        using SpanOwner<double> positive = SpanOwner<double>.Allocate(length, AllocationMode.Clear);
        using SpanOwner<double> negative = SpanOwner<double>.Allocate(length, AllocationMode.Clear);
        Span<double> above = positive.Span;
        Span<double> below = negative.Span;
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

            stacked[row] = held.Replotted(layers[row].Rebuilt(Published(lower), Published(upper)));
        }

        return toSeq(stacked);

        static Samples Published(float[] values) => Samples.Immutable(ImmutableCollectionsMarshal.AsImmutableArray(values));
    }

    private static Fin<(AxisRange Domain, ReadOnlyMemory<float> Values, Func<Samples, Samples, Figure> Rebuilt)> Layered(Series series)
        => series.Plotted.Bind(static figure => figure switch {
            Figure.Curve curve => Some((curve.Domain, curve.Samples.Values, (Func<Samples, Samples, Figure>)((baseline, upper) => curve
                with { Samples = upper, Fill = curve.Fill.Map(_ => (Floor)new Floor.Lower(baseline)) }))),
            Figure.Bars bars => Some((bars.Domain, bars.Values.Values, (Func<Samples, Samples, Figure>)((baseline, upper) => bars
                with { Values = upper, Floor = new Floor.Lower(baseline) }))),
            Figure.Path or Figure.Region or Figure.Graph or Figure.Grid or Figure.Points or Figure.Box or Figure.Field or Figure.Label => None,
        }).ToFin(Fault.Of(ChartReason.Unstackable, series.Name));
}
