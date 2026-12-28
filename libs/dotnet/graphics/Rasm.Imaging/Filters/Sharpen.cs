using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Sharpen([property: Range(0d, 8d), Usual(0d, 2d)] float Sharpness = 0.5f) : IEffect<Sharpen> {
    public static Sharpen Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1d));

    [Description("Exposure-adjusted luminance contrast above which sharpening starts to ease"), Range(0d, double.PositiveInfinity), Usual(0d, 1d)]
    public float Onset { get; init; } = 0.2f;

    [Description("Exposure-adjusted luminance contrast at which sharpening stops"), Range(0d, double.PositiveInfinity), Usual(0d, 1d)]
    public float Ceiling { get; init; } = 0.85f;

    public Option<EffectReach> Reach(EffectContext context) => context.Reads.Bind(reads => reads(Sharpening(context)).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Sharpness is 0f || (float)Radius is 0f ? Option<EffectResult>.None : Some<EffectResult>(new Picture.Filtered(input, Sharpening(context)));

    private AdaptiveSharpen Sharpening(EffectContext context) {
        float exposure = float.Exp2((float)-context.Exposure);
        return new(Sharpness, (float)Radius.Pixels(context.Canvas), Onset * exposure, Ceiling * exposure, context.Working);
    }
}

public sealed record AdaptiveSharpen(float Amount, float Radius, float Onset, float Ceiling, Gamut Working) : ImageFilter;
