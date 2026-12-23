using System.ComponentModel;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;

namespace Rasm.Imaging.Effects.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CodecDamage(
    int Quality,
    [property: Description("Color layout the codec stores, chroma subsampling among them")] JpegColor ColorType,
    [property: Description("Times the picture passes through the codec, 0 resizing it to its coded size alone")] int Generations = 1) : IEffect<CodecDamage>,
    IDomains<CodecDamage> {
    public static Seq<DomainRule<CodecDamage>> Domains { get; } = [
        DomainRule.Of(static (CodecDamage state) => state.Quality, static _ => RasterCodec.Jpeg.Qualities with { Usual = Some((5d, 95d)) }),
        DomainRule.Of(static (CodecDamage state) => state.Generations, static _ => Scale.Count.Above(0d)),
    ];

    public static CodecDamage Default { get; } = new(75, JpegColor.Ratio420);

    public static CodecDamage Jpeg { get; } = Default with { Quality = 60, Coded = ScanLines.Create(360) };

    [Description("Line count the picture is coded at, its width kept to aspect")]
    public Option<ScanLines> Coded { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (Coded.Traverse(lines => PixelExtent.Validated(
                    int.CreateSaturating(double.Max(1d, double.Round(context.Extent.Width * (double)lines / context.Extent.Height, MidpointRounding.ToEven))), lines)).As(),
                RasterCodec.Jpeg.Validated(Quality, ColorType),
                Fault.Unless(Generations >= 0, ImagingReason.Range, Generations))
            .Apply((size, codec, _) => {
                PixelPass coded = new PixelPass.Quantized(
                    context.Formed ? input : context.Decoded(input), new QuantizationScheme.Jpeg(codec, Generations, size, VideoStandard.Encoding(context)));
                return Some<EffectResult>(context.Formed ? coded : context.Encoded(coded));
            })
            .As();
}
