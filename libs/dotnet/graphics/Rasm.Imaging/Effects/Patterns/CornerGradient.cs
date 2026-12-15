using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Effects.Patterns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CornerGradient(Unicolour TopLeft, Unicolour TopRight, Unicolour BottomRight, Unicolour BottomLeft, GeneratedLayer Layer) : IEffect<CornerGradient> {
    public static CornerGradient Default { get; } = new(Css.White, Css.Black, Css.White, Css.Black, GeneratedLayer.Default);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Some(Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.CornerColors(TopLeft, TopRight, BottomRight, BottomLeft, context.Encoding))));
}
