using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SceneExposure([property: Range(-10f, 10f)] float Stops = 0f) : IEffect<SceneExposure> {
    public static SceneExposure Default { get; } = new();

    public static Fin<SceneExposure> Metered(Vector3 light, Gamut working)
        => Vector3.Dot(working.Luminance, light) switch {
            > 0f and < float.PositiveInfinity and var luminance => new SceneExposure(float.Log2(Metering.MiddleGray / luminance)),
            var luminance => Fault.Of(ImagingReason.Range, luminance),
        };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) => Stops is 0f ? None : Some(input.Exposed(Stops));

    public EffectContext After(float mix, EffectContext context) => context with { Exposure = context.Exposure + Stops * mix };
}
