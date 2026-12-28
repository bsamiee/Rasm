using System.ComponentModel;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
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
    internal const int Quality = 95;

    public static readonly ImageFormat Exr = new("exr", toSeq(OutputDepth.Items).Filter(static depth => depth.Levels.IsNone).Strict(),
        Described | ImageFacts.Alpha | ImageFacts.Unbounded | ImageFacts.Integers | ImageFacts.Color | ImageFacts.Window | ImageFacts.Layers);
    public static readonly ImageFormat Tiff = new("tif", toSeq(OutputDepth.Items).Strict(), Described | ImageFacts.Alpha | ImageFacts.Unbounded | ImageFacts.Color | ImageFacts.Layers);
    public static readonly ImageFormat Png = new("png", [OutputDepth.UInt8, OutputDepth.UInt16], Described | Levelled | ImageFacts.Alpha | ImageFacts.Color);
    public static readonly ImageFormat Jpeg = new("jpg", [OutputDepth.UInt8], Described | ImageFacts.Color, lossy: true);
    public static readonly ImageFormat Radiance = new("hdr", [OutputDepth.Float16], ImageFacts.Unbounded | ImageFacts.Color | ImageFacts.Created | ImageFacts.Software | ImageFacts.Fields);
    public static readonly ImageFormat Dng = new("dng", [OutputDepth.Float32], Described | ImageFacts.Unbounded | ImageFacts.Color);
    public static readonly ImageFormat Heic = new("heic", [OutputDepth.UInt8, OutputDepth.UInt10], Described | Levelled | ImageFacts.Alpha | ImageFacts.Color, lossy: true);
    public static readonly ImageFormat Avif = new("avif", [OutputDepth.UInt8, OutputDepth.UInt10, OutputDepth.UInt12], Described | Levelled | ImageFacts.Alpha | ImageFacts.Color, lossy: true);
    public static readonly ImageFormat Bmp = new("bmp", [OutputDepth.UInt8], ImageFacts.Alpha | ImageFacts.Color | ImageFacts.Density);
    public static readonly ImageFormat Targa = new("tga", [OutputDepth.UInt8], ImageFacts.Alpha);

    public Seq<OutputDepth> Depths { get; }
    public ImageFacts Holds { get; }

    [Description("Whether a file is coded at a quality. Such a format also holds a gain map, and light above white with more than 8 bits")]
    public bool Lossy { get; }

    [Description("Qualities a lossy format is coded at")]
    public static Scale Qualities { get; } = Scale.Count.Within(1d, 100d);

    public string Extension => $".{Key}";

    private ImageFormat(string key, Seq<OutputDepth> depths, ImageFacts holds) : this(key, depths, holds, lossy: false) { }

    public static Option<ImageFormat> Of(string path)
        => Path.GetExtension(path).TrimStart('.').ToUpperInvariant() switch {
            "TIFF" => Tiff,
            "JPEG" => Jpeg,
            "HEIF" => Heic,
            var suffix => TryGet(suffix, out ImageFormat? format) ? Some(format) : None,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class JpegColors {
    extension(JpegColor color) {
        internal JpegColorType Type => color switch {
            JpegColor.Luminance => JpegColorType.Luminance,
            JpegColor.Ycbcr444 => JpegColorType.YCbCrRatio444,
            JpegColor.Ycbcr422 => JpegColorType.YCbCrRatio422,
            JpegColor.Ycbcr420 => JpegColorType.YCbCrRatio420,
            JpegColor.Ycbcr411 => JpegColorType.YCbCrRatio411,
            JpegColor.Ycbcr410 => JpegColorType.YCbCrRatio410,
            JpegColor.Rgb => JpegColorType.Rgb,
            JpegColor.Cmyk => JpegColorType.Cmyk,
            JpegColor.Ycck => JpegColorType.Ycck,
        };

        internal Fin<Option<IccProfile>> Tag(ColorEncoding encoding, Option<DateTimeOffset> created) => color switch {
            JpegColor.Luminance => encoding.Gray(created).ToFin(RasterFiles.Untagged(encoding)).Map(Some),
            JpegColor.Cmyk or JpegColor.Ycck => RasterFiles.Implied(encoding, created),
            JpegColor.Ycbcr444 or JpegColor.Ycbcr422 or JpegColor.Ycbcr420 or JpegColor.Ycbcr411 or JpegColor.Ycbcr410 or JpegColor.Rgb => RasterFiles.Profiled(encoding, created),
        };
    }
}
