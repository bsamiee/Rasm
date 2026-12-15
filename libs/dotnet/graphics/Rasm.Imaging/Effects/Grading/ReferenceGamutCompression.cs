using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Properties;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ReferenceGamutCompression(Option<Gamut> Target, GamutCompression Compression) : IEffect<ReferenceGamutCompression>, IDomains<ReferenceGamutCompression> {
    public static ReferenceGamutCompression Default { get; } = new(None, GamutCompression.Reference);

    public static Seq<DomainRule<ReferenceGamutCompression>> Domains { get; } =
        [DomainRule.Of((ReferenceGamutCompression state) => state.Target, static _ => [None, .. Gamut.Known.Map(static gamut => Some(gamut))])];

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Some<PixelPass>(new PixelPass.Point(input, Compression.Within(context.Working, Target.IfNone(context.Working))));
}
