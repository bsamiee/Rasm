using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Softens and scales brightness and color differences independently in the video signal")]
public sealed record LumaChroma : IEffect<LumaChroma> {
    public static LumaChroma Default { get; } = new();
    public static LumaChroma LumaOnly { get; } = new() { Chroma = 0f };
    public static LumaChroma ChromaOnly { get; } = new() { Luma = 0f, Pedestal = 0.5f };

    public MatrixCoefficients Matrix { get; init; } = MatrixCoefficients.Rec709;
    [Usual(0d, 2d)] public float Luma { get; init; } = 1f;
    [Usual(-1d, 1d)] public float Pedestal { get; init; }
    [Usual(0d, 2d)] public float Chroma { get; init; } = 1f;
    public ShortSideLength LumaSoftening { get; init; } = ShortSideLength.Create(0f);
    public ShortSideLength ChromaSoftening { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(2d));

    public Option<EffectReach> Reach(EffectContext context)
        => Softening(context, (float)LumaSoftening > (float)ChromaSoftening ? LumaSoftening : ChromaSoftening).Match(
            Some: filter => context.Reads.Bind(reads => reads(filter).ToOption()), None: static () => Some(new EffectReach(0)));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Matrix.Decomposed(input, context, planes => {
            Picture Plane(ShortSideLength width) => Softening(context, width).Fold(planes, static (source, filter) => new Picture.Filtered(source, filter));
            Picture combined = new Picture.Positional(Plane(LumaSoftening), new PositionalOperation.Channels(
                Plane(ChromaSoftening), ChannelSource.InputRed, ChannelSource.SourceGreen, ChannelSource.SourceBlue, ChannelSource.InputAlpha));
            return new Picture.Point(combined, new ColorTransform.Affine(Matrix4x4.CreateScale(Luma, Chroma, Chroma) with { M41 = Pedestal }));
        }).Map(static picture => Some<EffectResult>(picture));

    private static Option<ImageFilter.Gaussian> Softening(EffectContext context, ShortSideLength width)
        => width > 0f ? Some(new ImageFilter.Gaussian(width.Pixels(context.Canvas), WrapMode.Mirror)) : None;
}
