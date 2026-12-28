using System.Text.Json;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using SixLabors.ImageSharp.Formats.Jpeg;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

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

    internal static ReadOnlySpan<byte> Signature => [0xFF, 0xD8, 0xFF];

    private JpegCodec(int quality, JpegColor color) => (Quality, Color) = (quality, color);

    [MethodShape]
    public static Fin<JpegCodec> Validated(int quality, JpegColor color)
        => Fault.Unless(quality >= Qualities.Low && quality <= Qualities.High, ImagingReason.Range, quality).Map(_ => new JpegCodec(quality, color));
}
