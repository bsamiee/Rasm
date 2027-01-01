using System.Runtime.Versioning;
using CoreImage;
using Foundation;
using ImageIO;
using Microsoft.Win32.SafeHandles;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using UniformTypeIdentifiers;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos26.0")]
internal static class AppleFiles {
    private sealed record Original(Func<NSDictionary, CIImage?> Image, Func<CGImageSource?> Source) {
        internal IO<CIImage> Open(Func<NSDictionary> options, string name)
            => use(IO.lift(() => {
                using NSDictionary properties = options();
                return Optional(Image(properties)).ToFin(Fault.Of(ImagingReason.Unreadable, name));
            }));
    }

    internal static Seq<string> Extensions()
        => toSeq(CGImageSource.TypeIdentifiers).Choose(static identifier => Optional(identifier).Bind(static held => Optional(UTType.CreateFromIdentifier(held)))
            .Filter(static type => type.ConformsTo(UTTypes.Image)).Bind(static type => Optional(type.PreferredFilenameExtension)).Map(static extension => $".{extension}")).Strict();

    internal static IO<OpenedImage> Image(ImageBytes bytes, string name)
        => from original in bytes switch {
            SafeFileHandle => use(() => NSUrl.FromFilename(Path.GetFullPath(name))).Map(static address => new Original(options => CIImage.FromUrl(address, options), () => CGImageSource.FromUrl(address))),
            ReadOnlyMemory<byte> data => use(() => CoreImageFrames.Copied(data.Span)).Map(static held => new Original(options => CIImage.FromData(held, options), () => CGImageSource.FromData(held))),
        }
           from metadata in Described(original, name)
           select OpenedImage.Of(metadata, reading => Pixels(original, name).Map(pixels => reading.Values ? pixels.As(new PixelContent.Values()) : pixels));

    private static IO<PixelReader> Pixels(Original original, string name)
        => from gamut in original.Open(static () => new NSDictionary(), name)
               .Map(static stored => stored.ColorSpace is { IsWideGamutRgb: true } ? Gamut.DisplayP3 : Gamut.StandardRgb).Bracket()
           from image in original.Open(static () => new CIImageInitializationOptions { ApplyOrientationProperty = true }.Dictionary, name)
           let encoding = image.ContentHeadroom > 1f ? ColorEncoding.Linear(gamut) : new ColorEncoding(gamut, Transfer.Gamma.Srgb)
           from space in AppleColorSpaces.Of(encoding)
           from extent in IO.lift(PixelExtent.Validated((int)image.Extent.Width, (int)image.Extent.Height))
           let content = new PixelContent.Colors(AlphaConvention.Associated, encoding) { Headroom = float.Max(1f, image.ContentHeadroom) }
           select PixelReader.Declared(extent, content) with { Read = region => image.ToFrame(content, space, region) };

    private static IO<FileMetadata> Described(Original original, string name)
        => (from source in use(IO.lift(() => Optional(original.Source()).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
            from held in IO.lift(Fault.Unless(source.ImageCount > 0, ImagingReason.UnknownFormat, name))
            from properties in use(IO.lift(() => Optional(source.CopyProperties(dict: null, (int)source.GetPrimaryImageIndex())).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
            let tiff = properties[CGImageProperties.TIFFDictionary] as NSDictionary
            let exif = properties[CGImageProperties.ExifDictionary] as NSDictionary
            select FileMetadata.Of(
                Text(tiff?[CGImageProperties.TIFFSoftware]),
                [(Text(exif?[CGImageProperties.ExifDateTimeOriginal]), Text(exif?[CGImageProperties.ExifOffsetTimeOriginal]).Bind(FileMetadata.Zoned)),
                    (Text(tiff?[CGImageProperties.TIFFDateTime]), Text(exif?[CGImageProperties.ExifOffsetTime]).Bind(FileMetadata.Zoned))],
                Optional(properties[CGImageProperties.DPIWidth] as NSNumber).Map(static width => width.DoubleValue),
                Text(tiff?[CGImageProperties.TIFFImageDescription]).ToSeq().Bind(FileMetadata.Fielded)) with {
                FocalLengthIn35mmFilm = Optional(exif?[CGImageProperties.ExifFocalLenIn35mmFilm] as NSNumber).Map(static length => length.UInt16Value),
            }).Bracket();

    private static Option<string> Text(NSObject? value) => Optional(value?.ToString());
}
