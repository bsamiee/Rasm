using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Detail;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Painterly : IEffect<Painterly> {
    public sealed record Classic : Painterly;

    public sealed record Anisotropic(float Sharpness = 1f, float Eccentricity = 1f) : Painterly {
        public ShortSideLength Uniformity { get; init; } = ShortSideLength.Of(4d, PixelExtent.Reference);
    }

    public ShortSideLength Size { get; init; } = ShortSideLength.Of(6d, PixelExtent.Reference);

    public static Painterly Default { get; } = new Anisotropic();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this switch {
            Classic => double.Floor(Size.Pixels(context.Extent)) switch {
                0d => Option<PixelPass>.None,
                var radius => Some(Kuwahara.Quadrants(input, radius)),
            },
            Anisotropic anisotropic => Kuwahara.Sectors(
                    input, Size.Pixels(context.Extent), anisotropic.Uniformity.Pixels(context.Extent) / 3d, anisotropic.Sharpness, anisotropic.Eccentricity)
                .Map(static pass => Some(pass)),
        };
}
