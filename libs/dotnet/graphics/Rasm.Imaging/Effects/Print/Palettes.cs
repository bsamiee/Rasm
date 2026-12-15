using System.ComponentModel;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Effects.Print;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PaletteReduction(
    [property: Description("Colors the palette derives from the picture, held to the quantizer's bounds, and none for its most")] Option<int> Colors,
    Dither Method,
    [property: Description("0 maps each light to its nearest palette color, 1 dithers at the method's full strength")] float DitherStrength = 1f) : IEffect<PaletteReduction> {
    public static PaletteReduction Default { get; } = new(None, Dither.FloydSteinberg);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Some<PixelPass>(new PixelPass.Quantized(input, new QuantizationScheme.Palette(new PaletteSource.Reduced(Colors), Method, DitherStrength)));
}

public sealed record PaletteMapping(
    Seq<Unicolour> Palette,
    Dither Method,
    [property: Description("0 maps each light to its nearest palette color, 1 dithers at the method's full strength")] float DitherStrength = 1f) : IEffect<PaletteMapping> {
    public static PaletteMapping Default { get; } = new([Css.Black, Css.Red, Css.Lime, Css.Blue, Css.Yellow, Css.Magenta, Css.Cyan, Css.White], Dither.FloydSteinberg);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => context.Table(Palette).Map(lights => Some<PixelPass>(new PixelPass.Quantized(input, new QuantizationScheme.Palette(new PaletteSource.Mapped(lights), Method, DitherStrength))));
}
