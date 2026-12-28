using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SceneExposure([property: Range(-SceneExposure.Reach, SceneExposure.Reach)] float Stops = 0f) : IEffect<SceneExposure>, IDomains<SceneExposure> {
    public static Seq<DomainRule<SceneExposure>> Domains { get; } = [
        DomainRule.Of(static (SceneExposure state) => state.Stops, static _ => Scale.Free.Within(-Reach, Reach) with { Usual = Some((-4d, 4d)) }),
    ];

    private const float Reach = 10f;

    public static SceneExposure Default { get; } = new();

    public static Fin<SceneExposure> Metered(Vector3 light, Gamut working)
        => float.Log2(Metering.MiddleGray / Vector3.Dot(working.Luminance, light)) switch {
            >= -Reach and <= Reach and var stops => new SceneExposure(stops),
            _ => Fault.Of(ImagingReason.Range, light),
        };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Stops is 0f ? None : Some<EffectResult>(input.Exposed(Stops));

    public EffectContext After(float mix, EffectContext context) => context with { Exposure = context.Exposure + double.Log2(double.Lerp(1d, double.Exp2(Stops), mix)) };
}
