using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record InkAdjustment(InkFamilies Inks, [property: Range(0f, 1f)] float Amount = 1f) : IEffect<InkAdjustment>, IDomains<InkAdjustment> {
    public static InkAdjustment Default { get; } = new(new InkFamilies(toSeq(Range(0, 6)).Map(static family => (family / 6f, default(InkChange)))));

    public static Seq<DomainRule<InkAdjustment>> Domains { get; } = [DomainRule.Of(static (InkAdjustment state) => state.Amount, static _ => Scale.Percent)];

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        InkChange Shared(InkChange change) => new(Amount * change.Ink, Amount * change.Black);
        InkFamilies inks = Inks with {
            Hues = Inks.Hues.Map(hue => (hue.Center, Shared(hue.Change))),
            Whites = Shared(Inks.Whites),
            Neutrals = Shared(Inks.Neutrals),
            Blacks = Shared(Inks.Blacks),
        };
        return inks.Hues.Map(static hue => hue.Change).Append([inks.Whites, inks.Neutrals, inks.Blacks]).ForAll(static change => change == default) ? Option<EffectResult>.None
            : EffectResult.Graded(input, new ColorTransform.SelectiveColor(inks, Vector3.Zero, 0f, context.Working));
    }
}
