using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using UnitsNet.Units;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GamutMapping(Gamut Target) : IEffect<GamutMapping>, IDomains<GamutMapping> {
    public static GamutMapping Default { get; } = new(Gamut.StandardRgb);
    public static GamutMapping Wide { get; } = new(Gamut.DisplayP3);
    public static Seq<DomainRule<GamutMapping>> Domains { get; } = [DomainRule.Of(static (GamutMapping state) => state.Target, static _ => Gamut.Known)];

    [Unit(RatioUnit.DecimalFraction)][Range(0f, 1f)][Usual(0.4d, 0.95d)] public Fraction Onset { get; init; } = Fraction.Clamped(0.8f);

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public float Peak { get; init; } = 1f;

    public bool Inverted { get; init; }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding target = ColorEncoding.Linear(Target);
        ColorTransform fit = new ColorTransform.GamutFit(context.Working, Target, (float)Onset, Peak * context.ReferenceWhite, Inverted);
        return EffectResult.Graded(input, ColorTransform.Of(Inverted
            ? [context.Encoding.To(target), fit, context.Encoding.Encode]
            : [context.Encoding.Decode, fit, target.To(context.Encoding)]));
    }
}
