using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Detail;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Sharpen(float Sharpness = 0f) : IEffect<Sharpen> {
    public static Sharpen Default { get; } = new();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Sharpness switch {
            0f => Option<PixelPass>.None,
            _ => Some(LocalContrast.Sharpened(input, Sharpness, context.Exposure, context.Working)),
        };
}
