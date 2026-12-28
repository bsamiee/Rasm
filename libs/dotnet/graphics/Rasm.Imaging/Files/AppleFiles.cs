using System.Runtime.Versioning;
using CoreImage;
using Foundation;
using ImageIO;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using UniformTypeIdentifiers;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos26.0")]
internal static class AppleFiles {
    private sealed record Original(Func<NSDictionary, CIImage?> Image, Func<CGImageSource?> Source);

    internal static Seq<string> Extensions()
        => toSeq(CGImageSource.TypeIdentifiers).Choose(static identifier => Optional(identifier).Bind(static held => Optional(UTType.CreateFromIdentifier(held)))
            .Filter(static type => type.ConformsTo(UTTypes.Image)).Bind(static type => Optional(type.PreferredFilenameExtension)).Map(static extension => $".{extension}")).Strict();

    internal static IO<OpenedImage> Image(ImageBytes bytes, string name)
        => from original in Opened(bytes)
           from metadata in Described(original, name)
           select OpenedImage.Of(metadata, reading => Pixels(original, name).Map(pixels => reading.Values ? pixels.As(new PixelContent.Values()) : pixels));

    private static IO<PixelReader> Pixels(Original original, string name)
        => from plain in use(static () => new NSDictionary())
           from stored in use(IO.lift(() => Optional(original.Image(plain)).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
           from image in use(IO.lift(() => Optional(original.Image(new CIImageInitializationOptions { ApplyOrientationProperty = true }.Dictionary)).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
           let gamut = stored.ColorSpace is { IsWideGamutRgb: true } ? Gamut.DisplayP3 : Gamut.StandardRgb
           let encoding = image.ContentHeadroom > 1f ? ColorEncoding.Linear(gamut) : new ColorEncoding(gamut, Transfer.Gamma.Srgb)
           from space in use(IO.lift(() => AppleColorSpaces.Of(encoding)))
           from extent in IO.lift(PixelExtent.Validated((int)image.Extent.Width, (int)image.Extent.Height))
           let content = new PixelContent.Colors(AlphaConvention.Associated, encoding) { Headroom = float.Max(1f, image.ContentHeadroom) }
           select PixelReader.Declared(extent, content) with { Read = region => image.ToFrame(content, space, region) };

    private static IO<FileMetadata> Described(Original original, string name)
        => (from source in use(IO.lift(() => Optional(original.Source()).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
            from held in IO.lift(Fault.Unless(source.ImageCount > 0, ImagingReason.UnknownFormat, name))
            from properties in use(IO.lift(() => Optional(source.CopyProperties(dict: null, (int)source.GetPrimaryImageIndex())).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
            let tiff = properties[ImageIO.CGImageProperties.TIFFDictionary] as NSDictionary
            let exif = properties[ImageIO.CGImageProperties.ExifDictionary] as NSDictionary
            select FileMetadata.Of(
                Text(tiff?[ImageIO.CGImageProperties.TIFFSoftware]),
                [(Text(exif?[ImageIO.CGImageProperties.ExifDateTimeOriginal]), Text(exif?[ImageIO.CGImageProperties.ExifOffsetTimeOriginal]).Bind(FileMetadata.Zoned)),
                    (Text(tiff?[ImageIO.CGImageProperties.TIFFDateTime]), Text(exif?[ImageIO.CGImageProperties.ExifOffsetTime]).Bind(FileMetadata.Zoned))],
                Optional(properties[ImageIO.CGImageProperties.DPIWidth] as NSNumber).Map(static width => width.DoubleValue),
                Text(tiff?[ImageIO.CGImageProperties.TIFFImageDescription]).ToSeq().Bind(FileMetadata.Fielded)) with {
                FocalLengthIn35mmFilm = Optional(exif?[ImageIO.CGImageProperties.ExifFocalLenIn35mmFilm] as NSNumber).Map(static length => length.UInt16Value),
            }).Bracket();

    private static Option<string> Text(NSObject? value) => Optional(value?.ToString());

    private static IO<Original> Opened(ImageBytes bytes)
        => bytes switch {
            FileStream file => use(() => NSUrl.FromFilename(file.Name)).Map(static address => new Original(options => CIImage.FromUrl(address, options), () => CGImageSource.FromUrl(address))),
            ReadOnlyMemory<byte> data => use(() => CoreImageFrames.Copied(data.Span)).Map(static held => new Original(options => CIImage.FromData(held, options), () => CGImageSource.FromData(held))),
        };
}
