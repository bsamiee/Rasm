using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Sharpen([property: Range(0d, 8d), Usual(0d, 2d)] float Sharpness = 0.5f) : IEffect<Sharpen> {
    public static Sharpen Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1d));

    [Description("Exposure-adjusted luminance contrast above which sharpening starts to ease")]
    public float Onset { get; init; } = 0.2f;

    [Description("Exposure-adjusted luminance contrast at which sharpening stops")]
    public float Ceiling { get; init; } = 0.85f;

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach((int)double.Ceiling(Radius.Pixels(context.Canvas)) + 1);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        float exposure = float.Exp2((float)-context.Exposure);
        return Sharpness is 0f || (float)Radius is 0f
            ? Option<EffectResult>.None
            : Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.AdaptiveSharpen(
                Sharpness, (float)Radius.Pixels(context.Canvas), Onset * exposure, Ceiling * exposure, context.Working)));
    }
}
