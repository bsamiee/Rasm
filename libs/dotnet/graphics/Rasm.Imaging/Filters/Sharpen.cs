using System.ComponentModel;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Sharpen(float Sharpness = 0.5f) : IEffect<Sharpen>, IDomains<Sharpen> {
    public static Seq<DomainRule<Sharpen>> Domains { get; } = [
        DomainRule.Of(static (Sharpen state) => state.Sharpness, static _ => Scale.Free.Within(0d, 8d) with { Usual = Some((0d, 2d)) }),
    ];

    public static Sharpen Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1d));

    [Description("Exposure-adjusted luminance contrast above which sharpening starts to ease")]
    public float Onset { get; init; } = 0.2f;

    [Description("Exposure-adjusted luminance contrast at which sharpening stops")]
    public float Ceiling { get; init; } = 0.85f;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        float exposure = float.Exp2((float)-context.Exposure);
        return Sharpness is 0f || (float)Radius is 0f
            ? Option<EffectResult>.None
            : Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.AdaptiveSharpen(
                Sharpness, (float)Radius.Pixels(context.Canvas), Onset * exposure, Ceiling * exposure, context.Working)));
    }
}
