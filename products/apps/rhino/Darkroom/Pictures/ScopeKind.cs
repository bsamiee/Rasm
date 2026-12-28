using Rasm.Imaging.Analysis;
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

    public static readonly ScopeKind Histogram = new(static _ => Option<VideoScope>.None);
    public static readonly ScopeKind Waveform = new(static working => s_plot.Map(plot => Some<VideoScope>(new VideoScope.Waveform(plot, working))));
    public static readonly ScopeKind Vectorscope = new(static _ => s_plot.Bind(static plot => VideoScope.Vectorscope.Validated(plot, YbrConfiguration.Rec709, magnification: 1f))
        .Map(static scope => Some<VideoScope>(scope)));
    public static readonly ScopeKind Chromaticity = new(static working => s_plot.Map(plot => Some<VideoScope>(new VideoScope.Chromaticity(plot, ColorEncoding.Linear(working)))));

    [UseDelegateFromConstructor]
    public partial Fin<Option<VideoScope>> Scoped(Gamut working);

    internal static Fin<HistogramScale.Exposure> Binned(Gamut working)
        => HistogramScale.Exposure.Validated(Count(HistogramStops), new LevelRange(HistogramStops.Low, HistogramStops.High), working);

    private static int Count(AxisRange range) => int.CreateChecked(range.Span * BinsPerStop);
}
