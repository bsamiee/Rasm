using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Optics;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Ghosts(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 1f, [property: Range(0d, double.PositiveInfinity)] float Knee = 0.1f,
    [property: Range(1, int.MaxValue)] int Iterations = 3, float Modulation = 0.25f) : IEffect<Ghosts> {
    public static Ghosts Default { get; } = new();

    public ShortSideLength Softness { get; init; } = ShortSideLength.Of(16d, PixelExtent.Reference);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Glare.Spread(input, Threshold, Knee,
            light => new PixelPass.Filtered(light, new ImageFilter.Ghosts((float)(Softness.Pixels(context.Extent) / 3d), Iterations, Modulation)),
            BlendingMode.Add, 1f, []);
}
