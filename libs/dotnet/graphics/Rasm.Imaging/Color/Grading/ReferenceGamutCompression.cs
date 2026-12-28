using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ReferenceGamutCompression(Option<Gamut> Target, GamutCompression Compression, bool ShowOutOfGamut = false)
    : IEffect<ReferenceGamutCompression>, IDomains<ReferenceGamutCompression> {
    public static ReferenceGamutCompression Default { get; } = new(None, GamutCompression.Reference);

    public static Seq<DomainRule<ReferenceGamutCompression>> Domains { get; } =
        [DomainRule.Of(static (ReferenceGamutCompression state) => state.Target, static _ => Gamut.Known)];

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => EffectResult.Graded(input, LutSpace.Of(new ColorEncoding(Target.IfNone(context.Working), new Transfer.Linear())).Around(
            context.Encoding, ShowOutOfGamut ? new ColorTransform.FixedFunction(FixedFunctionStyle.GamutCheck) : new ColorTransform.GamutCompression(Compression)));
}
