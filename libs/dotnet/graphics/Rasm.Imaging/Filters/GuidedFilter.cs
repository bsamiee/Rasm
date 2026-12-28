using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GuidedFilter : IEffect<GuidedFilter>, IDomains<GuidedFilter> {
    public static GuidedFilter Default { get; } = new();
    public static Seq<DomainRule<GuidedFilter>> Domains { get; } = [DomainRule.Of(static (GuidedFilter state) => state.Guide, static _ => EffectFiles.Picture)];

    [Description("Reference for edges. Uses this picture when empty.")]
    public Option<string> Guide { get; init; }

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));

    [Description("Pixels a side that share one average. Follows the radius when empty")]
    public Option<int> Downsample { get; init; }
    [Range(float.Epsilon, 1f)] public float EdgeTolerance { get; init; } = 0.04f;
    [Description("Weight of a step in color beside a step in light. At 0 two colors of equal light run together")]
    [Range(0f, 4f)] public float Color { get; init; } = 1f;

    public EffectNeeds Needs => new() { Images = Guide.ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Radius.Pixels(context.Canvas) switch {
            < 0.5d => Option<EffectResult>.None,
            var pixels =>
                from imported in Guide.Traverse(context.Image).As()
                let guide = imported.Map(frame => Picture.Of(frame, context.Encoding)).IfNone(input)
                let radius = int.CreateSaturating(double.Round(pixels, MidpointRounding.AwayFromZero))
                select Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.Guided(guide, radius, EdgeTolerance, context.Working) { Downsample = Downsample, Color = Color })),
        };
}
