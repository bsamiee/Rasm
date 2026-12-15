using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Optics;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Halation(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 2f, [property: Range(0d, double.PositiveInfinity)] float Knee = 1f)
    : IEffect<Halation> {
    public static Halation Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Of(64d * 0.2d, PixelExtent.Reference);
    public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 1d, 0x59 / 255d, 0d);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Glare.Spread(input, Threshold, Knee,
            light => new PixelPass.Filtered(
                new PixelPass.Point(light, new ColorTransform.Affine(Matrix4x4.CreateScale(context.Working.Linear(Color).AsVector3()))),
                new ImageFilter.Gaussian(Radius.Pixels(context.Extent) / 3d, WrapMode.Clamp)),
            BlendingMode.Add, 1f, []);
}
