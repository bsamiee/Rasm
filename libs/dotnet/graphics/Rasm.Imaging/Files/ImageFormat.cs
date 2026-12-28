using Rasm.Imaging.Pixels;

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
}

[SmartEnum<string>]
public sealed partial class ImageFormat {
    private const ImageFacts Described = ImageFacts.Density | ImageFacts.Created | ImageFacts.Software | ImageFacts.Fields;

    public static readonly ImageFormat Exr = new("exr", toSeq(OutputDepth.Items).Filter(static depth => depth.Levels.IsNone).Strict(),
        Described | ImageFacts.Alpha | ImageFacts.Unbounded | ImageFacts.Integers | ImageFacts.Color | ImageFacts.Window | ImageFacts.Layers);
    public static readonly ImageFormat Tiff = new("tif", toSeq(OutputDepth.Items).Strict(), Described | ImageFacts.Alpha | ImageFacts.Unbounded | ImageFacts.Color | ImageFacts.Layers);
    public static readonly ImageFormat Png = new("png", [OutputDepth.UInt8, OutputDepth.UInt16], Described | ImageFacts.Alpha | ImageFacts.Color);
    public static readonly ImageFormat Jpeg = new("jpg", [OutputDepth.UInt8], Described | ImageFacts.Color);
    public static readonly ImageFormat Radiance = new("hdr", [OutputDepth.Float16], ImageFacts.Unbounded | ImageFacts.Color | ImageFacts.Created | ImageFacts.Software | ImageFacts.Fields);
    public static readonly ImageFormat Dng = new("dng", [OutputDepth.Float32], Described | ImageFacts.Unbounded | ImageFacts.Color);
    public static readonly ImageFormat Heic = new("heic", [OutputDepth.UInt8, OutputDepth.UInt10], Described | ImageFacts.Color);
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
