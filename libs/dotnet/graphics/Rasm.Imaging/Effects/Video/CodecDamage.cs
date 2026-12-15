using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Effects.Video;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CodecDamage(
    [property: Range(1, 100)] int Quality,
    [property: Description("Color layout the codec stores, chroma subsampling among them")] JpegColor ColorType,
    [property: Description("Times the picture passes through the codec, 0 resizing it to its coded size alone")] int Generations = 1) : IEffect<CodecDamage> {
    public static CodecDamage Default { get; } = new(75, JpegColor.Ratio420);

    public static CodecDamage Jpeg { get; } = Default with { Quality = 60, Coded = ScanLines.Create(360) };

    [Description("Line count the picture is coded at, its width kept to aspect")]
    public Option<ScanLines> Coded { get; init; }

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (Coded.Traverse(lines => PixelExtent.Validated(
                    int.CreateSaturating(double.Max(1d, double.Round(context.Extent.Width * (double)lines / context.Extent.Height, MidpointRounding.ToEven))), lines)).As(),
                RasterCodec.Jpeg.Validated(Quality, ColorType))
            .Apply((size, codec) => Some<PixelPass>(new PixelPass.Quantized(input, new QuantizationScheme.Jpeg(codec, Generations, size, VideoStandard.Encoding(context)))))
            .As();
}
