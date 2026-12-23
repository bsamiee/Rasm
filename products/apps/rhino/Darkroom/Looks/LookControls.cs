using Rasm.Imaging.Effects;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;

namespace Darkroom.Looks;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LookControls(Look.Stack Look, Seq<Look.Stack> Variations) {
    private GradeChange Strength => new(EffectChain.Empty, Look.Effects);

    internal Seq<Property<EffectChain, float>> Settings => Control(new Key.Named(nameof(Strength)), "Strength", Strength).Cons(Variations.Map(variation =>
        Control(new Key.Named(variation.Id.ToString("D")), variation.Name, new GradeChange(Look.Effects, variation.Effects)))).Strict();

    internal Fin<GradeChange> Edits(EffectChain grade)
        => from strength in Strength.Over(EffectChain.Empty, Strength.Share(grade))
           from projected in Variations.FoldM(strength, (held, variation) => new GradeChange(Look.Effects, variation.Effects) switch {
               var change => change.Over(held, change.Share(grade)),
           }).As()
           select new GradeChange(projected, grade);

    private static Property<EffectChain, float> Control(Key key, string name, GradeChange change)
        => new(key, name, grade => Some(change.Share(grade))) {
            Write = Some<Func<EffectChain, float, Fin<EffectChain>>>((grade, share) => change.Over(grade, share - change.Share(grade))),
            Domain = static _ => new Domain<float>.Measured(Scale.Percent),
        };
}
