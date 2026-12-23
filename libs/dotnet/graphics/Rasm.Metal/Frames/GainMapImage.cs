using System.Numerics;
using System.Runtime.CompilerServices;
using CoreGraphics;
using CoreImage;
using Foundation;
using ImageIO;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using UniformTypeIdentifiers;

namespace Rasm.Metal.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GainMapContainer {
    public static readonly GainMapContainer Heic = new(UTTypes.Heic, static (context, image, display, options) =>
        Optional(CIFormat.Rgba8.GetConstant()).ToFin(Fault.Of(ImagingReason.Unsupported, CIFormat.Rgba8))
            .Bind(format => Optional(context.GetHeifRepresentation(image, (CIFormat)format, display, options)).ToFin(Fault.Of(ImagingReason.Refused, UTTypes.Heic.Identifier))));
    public static readonly GainMapContainer Jpeg = new(UTTypes.Jpeg, static (context, image, display, options) =>
        Optional(context.GetJpegRepresentation(image, display, options)).ToFin(Fault.Of(ImagingReason.Refused, UTTypes.Jpeg.Identifier)));

    public string Extension { get; }
    internal UTType Type { get; }
    internal Func<CIContext, CIImage, CGColorSpace, CIImageRepresentationOptions, Fin<NSData>> Encode { get; }

    private GainMapContainer(UTType type, Func<CIContext, CIImage, CGColorSpace, CIImageRepresentationOptions, Fin<NSData>> encode)
        : this(type.Identifier, $".{type.PreferredFilenameExtension}", type, encode) { }
}

public sealed record GainMapImage(PixelFrame Frame, GainMapContainer Container, int Quality) {
    public IO<Unit> Write(FileMetadata metadata, Stream stream) => ImageDestination.Write(Frame, Container, Quality, metadata, stream);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ImageDestination {
    public static IO<Unit> Write(PixelFrame frame, UTType type, NSString encodeRequest, int quality, FileMetadata metadata, Stream stream)
        => Write(frame, type, quality, metadata, stream, (image, properties, _, share) =>
            from data in use(static () => new NSMutableData())
            from destination in use(IO.lift(() => Optional(CGImageDestination.Create(data, type.Identifier, 1))
                .ToFin(Fault.Of(ImagingReason.Unsupported, type.Identifier))))
            from added in IO.lift(() => {
                properties[CGImageDestinationOptionsKeys.EncodeRequest] = encodeRequest;
                destination.AddImage(image, new CGImageDestinationOptions(properties) { LossyCompressionQuality = share });
            })
            from closed in IO.lift(() => Fault.Unless(destination.Close(), ImagingReason.Refused, type.Identifier))
            select (NSData)data);

    internal static IO<Unit> Write(PixelFrame frame, GainMapContainer container, int quality, FileMetadata metadata, Stream stream)
        => Write(frame, container.Type, quality, metadata, stream, (image, properties, encoding, share) =>
            from hdr in use(() => new CIImage(image))
            from tone in use(() => new CIToneMapHeadroom { InputImage = hdr, TargetHeadroom = 1f })
            from baseImage in use(IO.lift(() => Optional(tone.OutputImage).ToFin(Fault.Of(ImagingReason.Refused, nameof(CIToneMapHeadroom)))))
            from tagged in use(() => baseImage.CreateBySettingProperties(properties))
            let baseName = encoding.Gamut == Gamut.Rec2020 ? CGColorSpaceNames.ItuR_2020
                : encoding.Gamut == Gamut.DisplayP3 ? CGColorSpaceNames.DisplayP3 : CGColorSpaceNames.Srgb
            from display in use(IO.lift(AppleColorSpaces.Named(baseName)))
            from context in IO.lift(ColorPixels.Context.Value)
            from key in IO.lift(ColorPixels.HdrImage.Value)
            from settings in use(() => new NSMutableDictionary { [key] = hdr })
            let options = new CIImageRepresentationOptions(settings) { LossyCompressionQuality = share }
            from encoded in use(IO.lift(() => container.Encode(context, tagged, display, options)))
            select encoded);

    private static IO<Unit> Write(
        PixelFrame frame, UTType type, int quality, FileMetadata metadata, Stream stream, Func<CGImage, NSMutableDictionary, ColorEncoding, float, IO<NSData>> encode)
        => (from _ in IO.lift(Fault.Unless(quality >= RasterCodec.Jpeg.Qualities.Low && quality <= RasterCodec.Jpeg.Qualities.High, ImagingReason.Range, quality))
            from encoding in IO.lift(frame.Content.Encoding.ToFin(Fault.Of(ImagingReason.Unsupported, frame.Content)))
            from space in use(IO.lift(AppleColorSpaces.Opened(encoding)))
            from bytes in use(IO.lift(() => ColorPixels.Read(frame, ColorPixels.Copied)))
            from provider in use(() => new CGDataProvider(bytes))
            from bitmap in use(() => new CGImage(frame.Extent.Width, frame.Extent.Height, 8 * sizeof(float), 8 * Unsafe.SizeOf<Vector4>(),
                ColorPixels.RowBytes(frame.Extent), space, ColorPixels.Bitmap, provider, decode: null, shouldInterpolate: false, CGColorRenderingIntent.Default))
            from image in space.UsesExtendedRange || space.UsesItur2100TF
                ? use(IO.lift(() => Optional(bitmap.CopyWithCalculatedHdrStats()).ToFin(Fault.Of(ImagingReason.Refused, encoding))))
                : IO.pure(bitmap)
            from properties in Properties(metadata)
            from data in encode(image, properties, encoding, (float)(quality / RasterCodec.Jpeg.Qualities.High))
            from encoded in use(data.AsStream)
            from written in IO.liftAsync(environment => encoded.CopyToAsync(stream, environment.Token).ToUnit())
            select written)
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, (type.Identifier, frame.Extent), inner: error)));

    private static IO<NSMutableDictionary> Properties(FileMetadata metadata)
        => from properties in use(static () => new NSMutableDictionary())
           from description in IO.lift(metadata.Description)
           from populated in IO.lift(() => {
               using NSMutableDictionary tiff = new();
               using NSMutableDictionary exif = new();
               metadata.Software.Iter(value => new CGImagePropertiesTiff(tiff).Software = value);
               description.Iter(value => {
                   using NSString description = new(value);
                   tiff[ImageIO.CGImageProperties.TIFFImageDescription] = description;
               });
               metadata.Stamp.Iter(value => {
                   using NSString stamp = new(value);
                   tiff[ImageIO.CGImageProperties.TIFFDateTime] = stamp;
                   exif[ImageIO.CGImageProperties.ExifDateTimeOriginal] = stamp;
               });
               metadata.Zone.Iter(value => {
                   using NSString zone = new(value);
                   exif[ImageIO.CGImageProperties.ExifOffsetTimeOriginal] = zone;
               });
               metadata.Density.Iter(value => {
                   NSNumber density = NSNumber.FromDouble(value);
                   properties[ImageIO.CGImageProperties.DPIWidth] = density;
                   properties[ImageIO.CGImageProperties.DPIHeight] = density;
               });
               properties[ImageIO.CGImageProperties.TIFFDictionary] = tiff;
               properties[ImageIO.CGImageProperties.ExifDictionary] = exif;
           })
           select properties;
}
