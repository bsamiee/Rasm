using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Effects.Formation;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record OutputDither(Dither Method, [property: Range(0f, 2f)] float Amount = 1f) : IEffect<OutputDither> {
    public static OutputDither Default { get; } = new(Dither.WhiteNoise);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => context.Depth.Bind(static depth => depth.Levels).Map(PixelPass (levels) => new PixelPass.Quantized(input, new QuantizationScheme.Uniform(levels, Method, Amount)));
}
