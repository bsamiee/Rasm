using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ContrastGrade(
    [property: Range(0.01f, 4f)] float Amount = 1f,
    [property: Description("Stops from middle gray where contrast turns")][property: Range(-7f, 7f)] float Pivot = 0f,
    [property: Range(-1f, 1f)] float Vibrance = 0f,
    [property: Range(0f, 4f)] float Saturation = 1f) : IEffect<ContrastGrade>, IDomains<ContrastGrade> {
    public static Seq<DomainRule<ContrastGrade>> Domains { get; } = [
        DomainRule.Of(static (ContrastGrade state) => state.Amount, static _ => Scale.Free.Within(0.01d, 4d) with { Usual = Some((0.5d, 2d)) }),
    ];

    public static ContrastGrade Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => EffectResult.Graded(input, (GradingPrimary.Neutral(GradingStyle.Linear) with {
            Contrast = GradingRgbm.Unit with { Master = Amount },
            Pivot = Pivot,
            Vibrance = Vibrance,
            Saturation = Saturation,
        }).Graded(GradingStyle.Linear, context.Working));
}
