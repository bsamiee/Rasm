using System.Numerics.Tensors;
using Rasm.UI.Editing;

namespace Rasm.UI.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Charts {
    public static View Histogram(params Seq<(string Label, Seq<double> Values)> series)
        => Overlaid(series, static (label, samples) => Series.Histogram(new Key.Named(label), label, samples));

    public static View Line(params Seq<(string Label, Seq<double> Values)> series) => Overlaid(series, static (label, samples) => new Series(label, new Figure.Curve(samples)));

    private static View Overlaid(Seq<(string Label, Seq<double> Values)> series, Func<string, Samples, Fin<Series>> plotted)
        => series.Traverse(held => plotted(held.Label, Sampled(held.Values))).As().Match(Succ: static made => (View)new Chart(made), Fail: Chart.Refused);

    private static Samples Sampled(Seq<double> values) {
        float[] narrowed = new float[values.Count];
        TensorPrimitives.ConvertTruncating(values.AsSpan(), narrowed.AsSpan());
        return new Samples(narrowed);
    }
}
