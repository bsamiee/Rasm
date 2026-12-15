using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Effects.Print;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PaletteReduction(Option<int> Colors, Dither Method, float DitherStrength = 1f) : IEffect<PaletteReduction> {
    public static PaletteReduction Default { get; } = new(None, Dither.FloydSteinberg);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Some<PixelPass>(new PixelPass.Quantized(input, new QuantizationScheme.Palette(new PaletteSource.Reduced(Colors), Method, DitherStrength)));
}
