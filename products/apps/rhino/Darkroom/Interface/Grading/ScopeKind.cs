using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Skia.Plotting;

namespace Darkroom.Interface.Grading;

[SmartEnum]
internal sealed partial class ScopeKind {
    private static readonly Fin<PixelExtent> s_plot = PixelExtent.Validated(256, 256);

    internal const int ContourInterval = 2;
    internal const float BurnStops = 3.4f;
    internal const float HighlightQuantile = 0.995f;

    public static AxisRange Stops { get; } = AxisRange.Validated(-8f, 6f).ThrowIfFail();

    internal const int BinsPerStop = 8;
    internal static AxisRange HistogramStops { get; } = AxisRange.Validated(Stops.Low, 16f).ThrowIfFail();

    public static readonly ScopeKind Histogram = new(static working => Scope.Histogram.Validated(int.CreateChecked(HistogramStops.Span * BinsPerStop),
        HistogramStops.Low, HistogramStops.High, working).Map(static Scope (scope) => scope));
    public static readonly ScopeKind Waveform = new(static working => s_plot.Map(plot => (Scope)new Scope.Waveform(plot, working)));
    public static readonly ScopeKind Vectorscope = new(static _ => s_plot.Bind(static plot => Scope.Vectorscope.Validated(plot,
        YbrConfiguration.Rec709, magnification: 1f)).Map(static Scope (scope) => scope));
    public static readonly ScopeKind Chromaticity = new(static working => s_plot.Map(plot =>
        (Scope)new Scope.Chromaticity(plot, new ColorEncoding(working, new Transfer.Linear()))));

    [UseDelegateFromConstructor]
    public partial Fin<Scope> Scoped(Gamut working);
}
