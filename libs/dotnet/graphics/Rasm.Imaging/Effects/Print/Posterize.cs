using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Effects.Print;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Posterize(
    [property: Range(2, int.MaxValue)] int Levels = 9,
    [property: Description("0 posterizes each channel alone, 1 keeps the hue of each light")] float RetainHue = 0f,
    float DitherStrength = 0f) : IEffect<Posterize> {
    public static Posterize Default { get; } = new();

    public Option<ShortSideLength> DitherCell { get; init; }

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => from levels in Quantizer.Validated(Levels)
           from scheme in QuantizationScheme.Posterized.Validated(levels, DitherStrength, RetainHue, DitherCell.Map(cell => (float)cell.Pixels(context.Extent)).IfNone(1f))
           select Some<PixelPass>(new PixelPass.Quantized(input, scheme));
}
