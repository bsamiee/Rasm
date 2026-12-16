using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorMatch(
    Option<string> Reference,
    [property: Range(0f, 1f)] float Strength = 0.45f,
    [property: Range(0, byte.MaxValue)] int Rounds = 12,
    [property: Range(2, 128)] int Size = 33,
    [property: Range(2, 1024)] int Bins = 128,
    [property: Range(1, 256)] int SampleSide = 64,
    uint Seed = 0) : IEffect<ColorMatch>, IDomains<ColorMatch> {
    private static readonly ColorEncoding s_linear = new(Gamut.StandardRgb, new Transfer.Linear());

    public static ColorMatch Default { get; } = new(None);

    public static Seq<DomainRule<ColorMatch>> Domains { get; } = [
        DomainRule.Of(static (ColorMatch state) => state.Reference, static _ => EffectFiles.Picture),
        DomainRule.Of(static (ColorMatch state) => state.Strength, static _ => Scale.Percent),
    ];

    public EffectNeeds Needs => new() { Images = Strength is 0f || Rounds is 0 ? [] : Reference.ToSeq() };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Strength is 0f || Rounds is 0
            ? Option<EffectResult>.None
            : Reference.Traverse(path => Matched(input, context, path)).As();

    private Fin<EffectResult> Matched(PixelPass input, EffectContext context, string path)
        => (from reference in context.Image(path)
            from valid in Fault.Unless(Size is >= 2 and <= 128 && SampleSide is >= 1 and <= 256, ImagingReason.Range, (Size, SampleSide))
            from lattice in PixelExtent.Validated(Size, Size * Size)
            from samples in PixelExtent.Validated(
                int.Min(SampleSide, int.Max(context.Extent.Width, reference.Size.Width)),
                int.Min(SampleSide, int.Max(context.Extent.Height, reference.Size.Height)))
            let source = context.Encoding == s_linear ? input : new PixelPass.Point(input, context.Encoding.To(s_linear))
            let current = new PixelPass.Generated(lattice, new Matching.Fit(source, PixelPass.Of(reference, s_linear), samples, Rounds, Bins, Seed))
            let matched = context.Field(new Matching.Apply(source, current, Strength))
            select new PixelPass.Point(matched, s_linear.To(context.Encoding)))
            .Map<EffectResult>(static pass => pass);
}

public closed record Matching : ProceduralField {
    public sealed record Fit(PixelPass Source, PixelPass Reference, PixelExtent Samples, int Rounds, int Bins, uint Seed) : Matching;
    public sealed record Apply(PixelPass Source, PixelPass.Generated Table, float Strength) : Matching;
}
