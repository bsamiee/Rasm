using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LightLeak([property: Range(0d, double.PositiveInfinity)] float Strength = 1f) : IEffect<LightLeak>, IDomains<LightLeak> {
    public static LightLeak Default { get; } = new();

    public static Seq<DomainRule<LightLeak>> Domains { get; } = [
        DomainRule.Of(static (LightLeak state) => state.Strength, static _ => Scale.Free with { Usual = Some((0d, 32d)) }),
    ];

    public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);
    public Angle Angle { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public uint Seed { get; init; }
    [Range(0f, 1f)] public Option<float> Progress { get; init; }

    [Description("Light at which a layer of the film holds no more, which turns the middle of a strong leak white")][Range(0d, 65504d)] public float Peak { get; init; } = 2f;
    [Description("Share of the light each layer passes to the next, red first and blue last")][Range(0d, 1d)] public float Transmission { get; init; } = 0.29f;
    [Description("Middle of the gaps along their side in heights of the picture, 0 at the center")][Range(-4d, 4d)] public float Place { get; init; }
    [Description("Heights of the picture over which the gaps lie")][Range(0d, 8d)] public float Scatter { get; init; } = 1f;
    [Description("Length of the widest gap in heights of the picture")][Range(0d, 8d)] public float Width { get; init; } = 0.35f;
    [Description("Way from a gap to the edge of the frame in heights of the picture, which softens its ends")][Range(0.0001d, 8d)] public float Distance { get; init; } = 0.05f;
    [Description("Heights of the picture after which the film base has taken all but 1/e of the light")][Range(0.0001d, 64d)] public float Reach { get; init; } = 0.3f;
    [Description("Share by which gaps differ in length, light and pace")][Range(0d, 1d)] public float Variation { get; init; } = 0.6f;
    [Description("Heights of the picture a gap moves to either side as the camera is handled")][Range(0d, 8d)] public float Drift { get; init; } = 0.2f;
    [Description("Gaps in the body")] public byte Openings { get; init; } = 3;

    public EffectNeeds Needs => Strength > 0f && Openings > 0 && Drift > 0f && Width > 0f ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from valid in Fault.Unless(Strength is >= 0f and < float.PositiveInfinity && Progress.ForAll(static at => at is >= 0f and <= 1f)
                   && Peak is >= 0f and <= 65504f && Transmission is >= 0f and <= 1f && Place is >= -4f and <= 4f && Scatter is >= 0f and <= 8f && Width is >= 0f and <= 8f
                   && Distance is >= 0.0001f and <= 8f && Reach is >= 0.0001f and <= 64f && Variation is >= 0f and <= 1f && Drift is >= 0f and <= 8f,
               ImagingReason.Range, this)
           let exposure = Strength * Progress.Map(static at => at is > 0f and < 1f ? float.SinPi(at) : 0f).IfNone(1f)
           select exposure is 0f || Openings is 0
               ? Option<EffectResult>.None
               : Some(context.Light(new Finishing.Leak(this, context.Working.Linear(Color).AsVector3(), (float)Clock.At(context).Held.TotalSeconds, exposure)));
}
