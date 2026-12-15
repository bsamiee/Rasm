using Rasm.UI.Plotting;

namespace Rasm.UI.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AxisDescription(Option<string> Title, Axis Axis) {
    public Seq<float> Gridlines { get; init; }
}

public sealed record SeriesDescription(string Label, Figure Figure);

public sealed record ChartDescription(string Title, Seq<AxisDescription> Axes, Seq<SeriesDescription> Series) {
    public Option<string> Summary { get; init; }
}
