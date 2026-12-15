using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Patterns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CornerGradient(Unicolour TopLeft, Unicolour TopRight, Unicolour BottomRight, Unicolour BottomLeft, GeneratedLayer Layer) : IEffect<CornerGradient> {
    public static CornerGradient Default { get; } = new(
        new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d),
        GeneratedLayer.Default);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Some(Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.CornerColors(TopLeft, TopRight, BottomRight, BottomLeft, context.Encoding))));
}
