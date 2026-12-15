using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Detail;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Clarity(float Highlights = 1f, float Shadows = 1f, float Detail = 1f) : IEffect<Clarity> {
    public ShortSideLength Cell { get; init; } = ShortSideLength.Of(64d, PixelExtent.Reference);
    public ShortSideLength Surround { get; init; } = ShortSideLength.Of(160d, PixelExtent.Reference);

    public static Clarity Default { get; } = new();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this switch {
            { Highlights: 1f, Shadows: 1f, Detail: 1f } => Option<PixelPass>.None,
            _ => Some<PixelPass>(new PixelPass.Filtered(
                input, new ImageFilter.LocalTone(Highlights, Shadows, Detail, Cell.Pixels(context.Extent), Surround.Pixels(context.Extent), context.Working))),
        };
}

public sealed record Sharpen(float Sharpness = 0f) : IEffect<Sharpen> {
    public static Sharpen Default { get; } = new();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Sharpness switch {
            0f => Option<PixelPass>.None,
            _ => Some(LocalContrast.Sharpened(input, Sharpness, context.Exposure, context.Working)),
        };
}
