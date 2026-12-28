using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Fits colors inside a set of primaries at constant Oklab hue, keeping the picture in its working space")]
public sealed record GamutMapping(Gamut Target) : IEffect<GamutMapping>, IDomains<GamutMapping> {
    public static GamutMapping Default { get; } = new(Gamut.StandardRgb);
    public static GamutMapping Wide { get; } = new(Gamut.DisplayP3);
    public static Seq<DomainRule<GamutMapping>> Domains { get; } = [DomainRule.Of(static (GamutMapping state) => state.Target, static _ => Gamut.Known)];

    public Fraction Onset { get; init; } = Fraction.Clamped(0.8f);
    [Description("Peak of the target in multiples of reference white")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public float Peak { get; init; } = 1f;
    public bool Inverted { get; init; }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding target = ColorEncoding.Linear(Target);
        ColorTransform fit = new ColorTransform.GamutFit(context.Working, Target, (float)Onset, Peak * context.ReferenceWhite, Inverted);
        return EffectResult.Graded(input, ColorTransform.Of(Inverted
            ? [context.Encoding.To(target), fit, context.Signal.Encode]
            : [context.Signal.Decode, fit, target.To(context.Encoding)]));
    }
}
