using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DustRemoval(
    [property: Description("Stops a speck stands out before it counts")][property: Range(0f, 8f)] float Threshold = 0.3f) : IEffect<DustRemoval>, IDomains<DustRemoval> {
    public static DustRemoval Default { get; } = new();

    public static Seq<DomainRule<DustRemoval>> Domains { get; } = [
        DomainRule.Of(static (DustRemoval state) => state.Threshold, static _ => Scale.Free.Within(0d, 8d) with { Usual = Some((0.1d, 2d)) }),
    ];

    [Description("Half width of the largest speck or scratch")]
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(4d));
    [Description("Times the texture around it a speck has to stand out")]
    [Range(0f, 64f)] public float Isolation { get; init; } = 6f;
    [Range(0f, 1f)] public float Dark { get; init; } = 1f;
    [Range(0f, 1f)] public float Bright { get; init; } = 1f;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        double radius = double.Round(Radius.Pixels(context.Canvas), MidpointRounding.ToEven);
        return radius is 0d || this is { Dark: 0f, Bright: 0f } ? Option<EffectResult>.None
            : Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.DefectRepair(new DefectBounds.Small(radius), Threshold, context.Working) {
                Isolation = Isolation, Dark = Dark, Bright = Bright, Reach = (float)(5d * radius),
            }));
    }
}
