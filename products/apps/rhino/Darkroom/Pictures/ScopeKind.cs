using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Skia.Plotting;
using Wacton.Unicolour;

namespace Darkroom.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class ScopeKind {
    private static readonly Fin<PixelExtent> s_plot = PixelExtent.Validated(256, 256);

    internal const int ContourInterval = 2;
    internal const float BurnStops = 3.4f;
    internal const float HighlightQuantile = 0.995f;

    public static AxisRange Stops { get; } = AxisRange.Validated(-8f, 6f).ThrowIfFail();

    internal const int BinsPerStop = 8;
    internal static AxisRange HistogramStops { get; } = AxisRange.Validated(Stops.Low, 16f).ThrowIfFail();
    internal static int VisibleBins { get; } = Count(Stops);

    public static readonly ScopeKind Histogram = new(static working => Rasm.Imaging.Analysis.Scope.Histogram.Validated(Count(HistogramStops),
        HistogramStops.Low, HistogramStops.High, working).Map(static Rasm.Imaging.Analysis.Scope (scope) => scope));
    public static readonly ScopeKind Waveform = new(static working => s_plot.Map(plot => (Rasm.Imaging.Analysis.Scope)new Rasm.Imaging.Analysis.Scope.Waveform(plot, working)));
    public static readonly ScopeKind Vectorscope = new(static _ => s_plot.Bind(static plot => Rasm.Imaging.Analysis.Scope.Vectorscope.Validated(plot,
        YbrConfiguration.Rec709, magnification: 1f)).Map(static Rasm.Imaging.Analysis.Scope (scope) => scope));
    public static readonly ScopeKind Chromaticity = new(static working => s_plot.Map(plot =>
        (Rasm.Imaging.Analysis.Scope)new Rasm.Imaging.Analysis.Scope.Chromaticity(plot, new ColorEncoding(working, new Transfer.Linear()))));

    [UseDelegateFromConstructor]
    public partial Fin<Rasm.Imaging.Analysis.Scope> Scoped(Gamut working);

    private static int Count(AxisRange range) => int.CreateChecked(range.Span * BinsPerStop);
}
