using System.Text.Json;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp.Formats.Jpeg;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum ImageFacts {
    None = 0,
    Alpha = 1 << 0,
    Unbounded = 1 << 1,
    Integers = 1 << 2,
    Color = 1 << 3,
    Window = 1 << 4,
    Layers = 1 << 5,
    Density = 1 << 6,
    Created = 1 << 7,
    Software = 1 << 8,
    Fields = 1 << 9,
    LightLevels = 1 << 10,
    Mastering = 1 << 11,
}

[SmartEnum<string>]
public sealed partial class ImageFormat {
    private const ImageFacts Described = ImageFacts.Density | ImageFacts.Created | ImageFacts.Software | ImageFacts.Fields;
    internal const ImageFacts Levelled = ImageFacts.LightLevels | ImageFacts.Mastering;

    public static readonly ImageFormat Exr = new("exr", toSeq(OutputDepth.Items).Filter(static depth => depth.Levels.IsNone).Strict(),
        Described | ImageFacts.Alpha | ImageFacts.Unbounded | ImageFacts.Integers | ImageFacts.Color | ImageFacts.Window | ImageFacts.Layers);
    public static readonly ImageFormat Tiff = new("tif", toSeq(OutputDepth.Items).Strict(), Described | ImageFacts.Alpha | ImageFacts.Unbounded | ImageFacts.Color | ImageFacts.Layers);
    public static readonly ImageFormat Png = new("png", [OutputDepth.UInt8, OutputDepth.UInt16], Described | Levelled | ImageFacts.Alpha | ImageFacts.Color);
    public static readonly ImageFormat Jpeg = new("jpg", [OutputDepth.UInt8], Described | ImageFacts.Color);
    public static readonly ImageFormat Radiance = new("hdr", [OutputDepth.Float16], ImageFacts.Unbounded | ImageFacts.Color | ImageFacts.Created | ImageFacts.Software | ImageFacts.Fields);
    public static readonly ImageFormat Dng = new("dng", [OutputDepth.Float32], Described | ImageFacts.Unbounded | ImageFacts.Color);
    public static readonly ImageFormat Heic = new("heic", [OutputDepth.UInt8, OutputDepth.UInt10], Described | Levelled | ImageFacts.Color);
    public static readonly ImageFormat Avif = new("avif", [OutputDepth.UInt8, OutputDepth.UInt10, OutputDepth.UInt12], Described | Levelled | ImageFacts.Alpha | ImageFacts.Color);
    public static readonly ImageFormat Bmp = new("bmp", [OutputDepth.UInt8], ImageFacts.Alpha | ImageFacts.Color | ImageFacts.Density);
    public static readonly ImageFormat Targa = new("tga", [OutputDepth.UInt8], ImageFacts.Alpha);

    public Seq<OutputDepth> Depths { get; }
    public ImageFacts Holds { get; }

    public string Extension => $".{Key}";

    public static Option<ImageFormat> Of(string path)
        => Path.GetExtension(path).TrimStart('.') switch {
            var suffix when string.Equals(suffix, "tiff", StringComparison.OrdinalIgnoreCase) => Some(Tiff),
            var suffix when string.Equals(suffix, "jpeg", StringComparison.OrdinalIgnoreCase) => Some(Jpeg),
            var suffix when string.Equals(suffix, "heif", StringComparison.OrdinalIgnoreCase) => Some(Heic),
            var suffix => TryGet(suffix, out ImageFormat? format) ? Some(format) : None,
        };
}

[SmartEnum<string>]
public sealed partial class JpegColor {
    public static readonly JpegColor Luminance = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Luminance)), JpegColorType.Luminance,
        static (encoding, created) => encoding.Gray(created).ToFin(RasterFiles.Untagged(encoding)).Map(Some));
    public static readonly JpegColor Ratio444 = new("ycbcr-444", JpegColorType.YCbCrRatio444, RasterFiles.Profiled);
    public static readonly JpegColor Ratio422 = new("ycbcr-422", JpegColorType.YCbCrRatio422, RasterFiles.Profiled);
    public static readonly JpegColor Ratio420 = new("ycbcr-420", JpegColorType.YCbCrRatio420, RasterFiles.Profiled);
    public static readonly JpegColor Ratio411 = new("ycbcr-411", JpegColorType.YCbCrRatio411, RasterFiles.Profiled);
    public static readonly JpegColor Ratio410 = new("ycbcr-410", JpegColorType.YCbCrRatio410, RasterFiles.Profiled);
    public static readonly JpegColor Rgb = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Rgb)), JpegColorType.Rgb, RasterFiles.Profiled);
    public static readonly JpegColor Cmyk = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Cmyk)), JpegColorType.Cmyk, RasterFiles.Implied);
    public static readonly JpegColor Ycck = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Ycck)), JpegColorType.Ycck, RasterFiles.Implied);

    internal JpegColorType Type { get; }

    [UseDelegateFromConstructor]
    internal partial Fin<Option<IccProfile>> Tag(ColorEncoding encoding, Option<DateTimeOffset> created);
}

public sealed record JpegCodec {
    public int Quality { get; }
    public JpegColor Color { get; }

    public static Scale Qualities { get; } = Scale.Count.Within(1d, 100d);
    public static JpegCodec Default { get; } = new(95, JpegColor.Ratio420);

    private JpegCodec(int quality, JpegColor color) => (Quality, Color) = (quality, color);

    [MethodShape]
    public static Fin<JpegCodec> Validated(int quality, JpegColor color)
        => Fault.Unless(quality >= Qualities.Low && quality <= Qualities.High, ImagingReason.Range, quality).Map(_ => new JpegCodec(quality, color));
}
