using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SceneExposure([property: Range(-SceneExposure.Reach, SceneExposure.Reach)] float Stops = 0f) : IEffect<SceneExposure> {
    private const float Reach = 10f;

    public static SceneExposure Default { get; } = new();

    public static Fin<SceneExposure> Metered(Vector3 light, Gamut working)
        => float.Log2(Metering.MiddleGray / Vector3.Dot(working.Luminance, light)) switch {
            >= -Reach and <= Reach and var stops => new SceneExposure(stops),
            _ => Fault.Of(ImagingReason.Range, light),
        };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) => Stops is 0f ? None : Some(input.Exposed(Stops));

    public EffectContext After(float mix, EffectContext context) => context with { Exposure = context.Exposure + double.Log2(double.Lerp(1d, double.Exp2(Stops), mix)) };
}
