using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record OutputDither(Dither Method, [property: Range(0f, 2f), Usual(0d, 2d)] float Amount = 1f) : IEffect<OutputDither> {
    public static OutputDither Default { get; } = new(Dither.BlueNoise);

    [Description("0 keeps the mean light of every level, 1 gives every level noise of equal strength")]
    public float Evenness { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Refreshed => Amount is not 0f && Method.Pattern is not (DitherPattern.Rounding or DitherPattern.Diffusion);

    public EffectNeeds Needs => Refreshed ? Clock.Reseeding : EffectNeeds.None;

    public Option<EffectReach> Reach(EffectContext context) => Amount is 0f ? new EffectReach(0) : Method.Pattern.Repeat.Map(static pixels => new EffectReach(0, pixels));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Depth.Bind(static depth => depth.Levels).Map(EffectResult (levels) => new Picture.Quantized(input, new QuantizationScheme.Uniform(
            levels, Method, Amount, Refreshed ? Clock.At(context).Period : 0u) { Encoding = context.Signal, Evenness = Evenness }));
}
