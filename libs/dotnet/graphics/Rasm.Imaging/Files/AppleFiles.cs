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
    internal static Seq<string> Extensions()
        => toSeq(CGImageSource.TypeIdentifiers).Choose(static identifier => Optional(identifier).Bind(static held => Optional(UTType.CreateFromIdentifier(held)))
            .Filter(static type => type.ConformsTo(UTTypes.Image)).Bind(static type => Optional(type.PreferredFilenameExtension)).Map(static extension => $".{extension}")).Strict();

    internal static IO<OpenedImage> Image(ImageBytes bytes, string name, int page = 0, bool orient = true, Option<PlaneRole> auxiliary = default)
        => from data in use(IO.lift(() => Optional(bytes.Read(NSData.FromStream)).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
           from source in use(IO.lift(() => Optional(CGImageSource.FromData(data)).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
           from found in IO.lift(Fault.Unless(source.ImageCount > 0, ImagingReason.UnknownFormat, name).Bind(_ => Fault.Unless(page >= 0 && page < source.ImageCount, ImagingReason.NoSamples, page)))
           let primary = (int)source.GetPrimaryImageIndex()
           let index = page is 0 ? primary : page <= primary ? page - 1 : page
           from metadata in Described(source, index, name)
           select OpenedImage.Of(metadata, reading => Pixels(source, index, orient, auxiliary, reading)) with { Pages = IO.pure((int)source.ImageCount) };

    private static IO<PixelReader> Pixels(CGImageSource source, int index, bool orient, Option<PlaneRole> auxiliary, ImageReading reading)
        => from image in use(IO.lift(() => {
            using NSDictionary options = new CIImageInitializationOptions {
                ApplyOrientationProperty = orient,
                AuxiliaryDepth = auxiliary == Some(PlaneRole.Depth) ? true : null,
                AuxiliaryHdrGainMap = auxiliary == Some(PlaneRole.GainMap) ? true : null,
            }.Dictionary;
            return Optional(CIImage.FromCGImageSource(source, (nuint)index, options)).ToFin(Fault.Of(ImagingReason.NoSamples, index));
        }))
           let stored = AppleColorSpaces.From(image.ColorSpace).IfNone(ColorEncoding.Srgb)
           let encoding = image.ContentHeadroom > 1f ? ColorEncoding.Linear(stored.Gamut) : stored
           let values = auxiliary.IsSome || reading.Values
           from space in Some(encoding).Filter(_ => auxiliary.IsNone).Traverse(AppleColorSpaces.Of).As()
           from extent in IO.lift(PixelExtent.Validated((int)image.Extent.Width, (int)image.Extent.Height))
           let content = values ? (PixelContent)new PixelContent.Values() : new PixelContent.Colors(AlphaConvention.Associated, encoding) { Headroom = float.MaxNumber(1f, image.ContentHeadroom) }
           select PixelReader.Declared(extent, content) with { Read = region => image.ToFrame(content, space.ValueUnsafe(), region) };

    private static IO<FileMetadata> Described(CGImageSource source, int index, string name)
        => (from properties in use(IO.lift(() => Optional(source.CopyProperties(dict: null, index)).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
            let tiff = properties[CGImageProperties.TIFFDictionary] as NSDictionary
            let exif = properties[CGImageProperties.ExifDictionary] as NSDictionary
            select FileMetadata.Of(
                Text(tiff?[CGImageProperties.TIFFSoftware]),
                [(Text(exif?[CGImageProperties.ExifDateTimeOriginal]), Text(exif?[CGImageProperties.ExifOffsetTimeOriginal]).Bind(FileMetadata.Zoned)),
                    (Text(tiff?[CGImageProperties.TIFFDateTime]), Text(exif?[CGImageProperties.ExifOffsetTime]).Bind(FileMetadata.Zoned))],
                Optional(properties[CGImageProperties.DPIWidth] as NSNumber).Map(static width => width.DoubleValue),
                Text(tiff?[CGImageProperties.TIFFImageDescription]).ToSeq().Bind(FileMetadata.Fielded)) with {
                VerticalDensity = Optional(properties[CGImageProperties.DPIHeight] as NSNumber).Map(static height => height.DoubleValue),
                LensFocalLength = Optional(exif?[CGImageProperties.ExifFocalLength] as NSNumber).Map(static length => UnitsNet.Length.FromMillimeters(length.DoubleValue)),
                Aperture = Optional(exif?[CGImageProperties.ExifFNumber] as NSNumber).Map(static aperture => aperture.FloatValue),
                FocalLengthIn35mmFilm = Optional(exif?[CGImageProperties.ExifFocalLenIn35mmFilm] as NSNumber).Map(static length => length.UInt16Value),
            }).Bracket();

    private static Option<string> Text(NSObject? value) => Optional(value?.ToString());
}
