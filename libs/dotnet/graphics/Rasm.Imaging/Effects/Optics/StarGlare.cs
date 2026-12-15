using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Optics;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StarGlare : IEffect<StarGlare> {
    public static StarGlare Default { get; } = new();

    public Iris Aperture { get; init; } = Iris.Create(6, double.Pi / 3d, 0d, 0d, 1d);
    public ShortSideLength Radius { get; init; } = ShortSideLength.Of(2d, PixelExtent.Reference);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Aperture.Obstruction switch {
            1d => Option<PixelPass>.None,
            _ => Glare.Spread(input, 0f, 0f,
                light => new PointSpread.Diffraction(Aperture, Radius.Pixels(context.Extent), context.Working).Convolved(light, context.Extent, WrapMode.Black),
                BlendingMode.Normal, 1f, []),
        };
}
