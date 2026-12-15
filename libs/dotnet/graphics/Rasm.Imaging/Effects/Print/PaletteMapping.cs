using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Print;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PaletteMapping(Seq<Unicolour> Palette, Dither Method, float DitherStrength = 1f) : IEffect<PaletteMapping> {
    public static PaletteMapping Default { get; } = new(
        Seq((0d, 0d, 0d), (1d, 0d, 0d), (0d, 1d, 0d), (0d, 0d, 1d), (1d, 1d, 0d), (1d, 0d, 1d), (0d, 1d, 1d), (1d, 1d, 1d)).Map(static corner => new Unicolour(ColourSpace.Rgb, corner)).Strict(),
        Dither.FloydSteinberg);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => context.Table(Palette).Map(lights => Some<PixelPass>(new PixelPass.Quantized(input, new QuantizationScheme.Palette(new PaletteSource.Mapped(lights), Method, DitherStrength))));
}
