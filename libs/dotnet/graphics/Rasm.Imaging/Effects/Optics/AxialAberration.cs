using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Optics;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AxialAberration : IEffect<AxialAberration> {
    public static AxialAberration Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Of(20d, PixelExtent.Reference);
    public Iris Aperture { get; init; } = Defocus.Default.Aperture;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => new PointSpread.Bokeh(Aperture, 0d, new Vector4(0.5f, 0f, 1f, 0f) * (float)Radius.Pixels(context.Extent)).Convolved(input, context.Extent, WrapMode.Clamp)
            .Map(static pass => Some(pass));
}
