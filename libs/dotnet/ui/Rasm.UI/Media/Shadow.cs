using SkiaSharp;

namespace Rasm.UI.Media;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Shadow(ColorValue Color, float Blur) {
    public float X { get; init; }
    public float Y { get; init; }
    public float Spread { get; init; }
    public bool Inside { get; init; }

    internal float Reach => MathF.Abs(float.MaxMagnitude(X, Y)) + FilterFunction.Blur.Reach * Blur + MathF.Abs(Spread);

    internal static float Outset(Seq<Shadow> shadows) => shadows.Filter(static shadow => !shadow.Inside).Map(static shadow => shadow.Reach).Max(0f);

    internal SKImageFilter Filtered(SKColorF color) {
        using SKImageFilter? morphed = (Inside ? -Spread : Spread) switch {
            > 0f and var grown => SKImageFilter.CreateDilate(grown, grown),
            < 0f and var shrunk => SKImageFilter.CreateErode(-shrunk, -shrunk),
            _ => null,
        };
        using SKImageFilter moved = SKImageFilter.CreateOffset(X, Y, morphed);
        using SKImageFilter blurred = SKImageFilter.CreateBlur(Blur, Blur, moved);
        using SKImageFilter? hollowed = Inside ? SKImageFilter.CreateBlendMode(SKBlendMode.DstOut, background: null, foreground: blurred) : null;
        using SKColorFilter tinted = color.Tinting();
        return SKImageFilter.CreateColorFilter(tinted, hollowed ?? blurred);
    }
}
