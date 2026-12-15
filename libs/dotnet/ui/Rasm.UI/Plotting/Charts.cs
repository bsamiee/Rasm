using Rasm.UI.Editing;

namespace Rasm.UI.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Charts {
    public static View Histogram(params Seq<(string Label, Seq<double> Values)> series)
        => series.Traverse(static held => Series.Histogram(new Key.Named(held.Label), held.Label, Sampled(held.Values))).As().Match(Succ: static made => (View)new Chart(made), Fail: Chart.Refused);

    public static View Line(params Seq<(string Label, Seq<double> Values)> series) => new Chart(series.Map(static held => new Series(held.Label, new Figure.Curve(Sampled(held.Values)))));

    private static Samples Sampled(Seq<double> values) => new(values.Map(static value => (float)value).ToArray());
}
