using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Effects.Optics;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record VeilingGlare(
    [property: Description("0 spreads as a frame Widest spans, 1 as one Narrowest spans"), Range(0d, 1d)] float Size = 0.5f) : IEffect<VeilingGlare> {
    public static VeilingGlare Default { get; } = new();

    [Description("Angle a frame's greater side spans at size 0")] public Angle Widest { get; init; } = Angle.FromDegrees(180);
    [Description("Angle a frame's greater side spans at size 1")] public Angle Narrowest { get; init; } = Angle.FromDegrees(10);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Glare.Spread(input, 0f, 0f,
            light => new PointSpread.Veiling(double.Lerp((double)Widest.Degrees, (double)Narrowest.Degrees, double.Cbrt(Size)) / int.Max(context.Extent.Width, context.Extent.Height))
                .Convolved(light, context.Extent, WrapMode.Black),
            BlendingMode.Normal, 1f, []);
}
