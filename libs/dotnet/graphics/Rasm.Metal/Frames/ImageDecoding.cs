using CoreImage;
using Foundation;
using ImageIO;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ImageDecoding {
    public static IO<PixelFrame> Read(string path, Option<string> layer = default)
        => layer.IsSome ? ImageFile.Read(path, layer) : Expanded(path).Bind(expanded => expanded.Match(
            Some: static frame => IO.pure(frame),
            None: () => ImageFile.Read(path) | @catch(Unknown, _ => FromSource(path, Decoded))));

    public static IO<FileMetadata> Metadata(string path)
        => ImageFile.Metadata(path) | @catch(Unknown, _ => FromSource(path, source =>
            from properties in use(IO.lift(() => Optional(source.CopyProperties(dict: null, (int)source.GetPrimaryImageIndex()))
                .ToFin(Fault.Of(ImagingReason.Unreadable, path))))
            let tiff = properties[ImageIO.CGImageProperties.TIFFDictionary] as NSDictionary
            let exif = properties[ImageIO.CGImageProperties.ExifDictionary] as NSDictionary
            let captured = Stamped(exif?[ImageIO.CGImageProperties.ExifDateTimeOriginal], exif?[ImageIO.CGImageProperties.ExifOffsetTimeOriginal])
            let modified = Stamped(tiff?[ImageIO.CGImageProperties.TIFFDateTime], exif?[ImageIO.CGImageProperties.ExifOffsetTime])
            select new FileMetadata(
                Optional(tiff?[ImageIO.CGImageProperties.TIFFSoftware]?.ToString()),
                captured || modified,
                Optional(properties[ImageIO.CGImageProperties.DPIWidth] as NSNumber).Map(static width => width.DoubleValue),
                Map<string, string>().AddOrUpdateRange(Optional(tiff?[ImageIO.CGImageProperties.TIFFImageDescription]?.ToString()).ToSeq().Bind(FileMetadata.Fielded)))));

    private static Option<DateTimeOffset> Stamped(NSObject? stamp, NSObject? zone)
        => from local in Optional(stamp?.ToString())
           from offset in Optional(zone?.ToString()).Bind(FileMetadata.Zoned)
           from created in FileMetadata.Stamped(local, offset)
           select created;

    private static bool Unknown(Error error) => error.FindFault(ImagingReason.UnknownFormat).IsSome;

    private static IO<T> FromSource<T>(string path, Func<CGImageSource, IO<T>> read)
        => FromUrl(path, address => use(IO.lift(() => Optional(CGImageSource.FromUrl(address)).ToFin(Fault.Of(ImagingReason.Unreadable, path))))
            .Bind(source => IO.lift(Fault.Unless(source.ImageCount > 0, ImagingReason.UnknownFormat, path)).Bind(_ => read(source))));

    private static IO<Option<PixelFrame>> Expanded(string path)
        => FromUrl(path, address => IO.lift(() => {
            using NSDictionary options = new CIImageInitializationOptions { AuxiliaryHdrGainMap = true }.Dictionary;
            using CIImage? gain = CIImage.FromUrl(address, options);
            return gain is not null;
        }).Bind(gain => gain ? Formed(address, path).Map(Some) : IO.pure(Option<PixelFrame>.None)));

    private static IO<T> FromUrl<T>(string path, Func<NSUrl, IO<T>> read)
        => use(() => NSUrl.FromFilename(path)).Bind(read).Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<T>(Fault.Contextualize(error, ImagingReason.Unreadable, path)));

    private static IO<PixelFrame> Formed(NSUrl address, string path)
        => from key in IO.lift(ColorPixels.ExpandToHdr.Value)
           from expand in use(static () => NSNumber.FromBoolean(value: true))
           from settings in use(() => new NSMutableDictionary { [key] = expand })
           let options = new CIImageInitializationOptions(settings) { ApplyOrientationProperty = true }
           from image in use(IO.lift(() => Optional(CIImage.FromUrl(address, options)).ToFin(Fault.Of(ImagingReason.Unreadable, path))))
           from light in IO.lift(AppleColorSpaces.LinearSrgb.Value)
           from frame in ColorPixels.Rendered(image, ColorMetadata.LinearSrgb.Content, light)
           select frame;

    private static IO<PixelFrame> Decoded(CGImageSource source)
        => from settings in use(static () => new CIImageInitializationOptions { ApplyOrientationProperty = true }.Dictionary)
           from image in use(() => new CIImage(source, source.GetPrimaryImageIndex(), settings))
           let hdr = image.ContentHeadroom > 1f
           from space in IO.lift((hdr ? AppleColorSpaces.LinearSrgb : AppleColorSpaces.Srgb).Value)
           from frame in ColorPixels.Rendered(image, new PixelContent.Colors(AlphaConvention.Associated, hdr ? ColorMetadata.LinearSrgb.Encoding : ColorEncoding.Srgb), space)
           select frame;
}
