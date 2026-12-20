using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorMatch(
    Option<string> Reference,
    [property: Range(0f, 1f)] float Strength = 0.65f,
    [property: Description("Share of luminance and contrast matched from the reference")][property: Range(0f, 1f)] float Tone = 1f,
    [property: Description("Share of color cast and palette matched from the reference")][property: Range(0f, 1f)] float Color = 1f,
    [property: Description("How strongly whites, grays, and blacks resist taking on a tint")][property: Range(0f, 1f)] float NeutralProtection = 0.75f,
    [property: Description("How strongly natural skin tones resist shifting toward the reference")][property: Range(0f, 1f)] float SkinProtection = 0.75f)
    : IEffect<ColorMatch>, IDomains<ColorMatch> {
    public static ColorMatch Default { get; } = new(None);

    public static Seq<DomainRule<ColorMatch>> Domains { get; } = [
        DomainRule.Of(static (ColorMatch state) => state.Reference, static _ => EffectFiles.Picture),
        DomainRule.Of(static (ColorMatch state) => state.Strength, static _ => Scale.Percent),
        DomainRule.Of(static (ColorMatch state) => state.Tone, static _ => Scale.Percent),
        DomainRule.Of(static (ColorMatch state) => state.Color, static _ => Scale.Percent),
        DomainRule.Of(static (ColorMatch state) => state.NeutralProtection, static _ => Scale.Percent),
        DomainRule.Of(static (ColorMatch state) => state.SkinProtection, static _ => Scale.Percent),
    ];

    public EffectNeeds Needs => new() { Images = Inactive ? [] : Reference.ToSeq() };

    private bool Inactive => Strength is 0f || (Tone is 0f && Color is 0f);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Inactive
            ? Option<EffectResult>.None
            : Reference.Traverse(path => Matched(input, context, path)).As();

    private Fin<EffectResult> Matched(PixelPass input, EffectContext context, string path)
        => (from reference in context.Image(path)
            let linear = ColorMetadata.LinearSrgb.Encoding
            let source = input.Converted(context.Encoding, linear)
            let stats = new PixelPass.Generated(Matching.Statistics.Extent, new Matching.Statistics(source, PixelPass.Of(reference, linear)))
            let model = new PixelPass.Generated(Matching.Model.Extent, new Matching.Model(stats))
            let matched = context.Field(new Matching.Apply(source, model, Strength, Tone, Color, NeutralProtection, SkinProtection))
            select matched.Converted(linear, context.Encoding))
            .Map<EffectResult>(static pass => pass);
}

public closed record Matching : ProceduralField {
    public sealed record Statistics(PixelPass Source, PixelPass Reference) : Matching {
        public static PixelExtent Extent { get; } = PixelExtent.Validated(64, 4).ThrowIfFail();
    }

    public sealed record Model(PixelPass Observations) : Matching {
        public static PixelExtent Extent { get; } = PixelExtent.Validated(Statistics.Extent.Width, 3).ThrowIfFail();
    }

    public sealed record Apply(PixelPass Source, PixelPass.Generated Transfer, float Strength, float Tone, float Color, float NeutralProtection, float SkinProtection) : Matching;
}
