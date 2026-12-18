using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CoreGraphics;
using CoreImage;
using Foundation;
using ImageIO;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using UniformTypeIdentifiers;

namespace Rasm.Metal.Frames;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GainMapContainer {
    public static readonly GainMapContainer Heic = new(UTTypes.Heic);
    public static readonly GainMapContainer Jpeg = new(UTTypes.Jpeg);

    private GainMapContainer(UTType type) : this(type.Identifier, $".{type.PreferredFilenameExtension}", type) { }

    public string Extension { get; }
    internal UTType Type { get; }
}

public sealed record GainMapImage(PixelFrame Frame, GainMapContainer Container, int Quality) {
    public IO<Unit> Write(FileMetadata metadata, Stream stream) => ImageDestination.Write(Frame, Container, Quality, metadata, stream);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ImageDestination {
    private static readonly HeldResource<NSString> s_hdrImage = new(static () => ImageDecoding.CoreImageKey("kCIImageRepresentationHDRImage"));

    private static readonly Seq<(ColorEncoding Encoding, NSString Space)> s_spaces = [
        (ColorEncoding.Srgb, CGColorSpaceNames.Srgb),
        (new(Gamut.StandardRgb, new Transfer.Linear()), CGColorSpaceNames.ExtendedLinearSrgb),
        (new(Gamut.DisplayP3, new Transfer.Linear()), CGColorSpaceNames.ExtendedLinearDisplayP3),
        (new(Gamut.Rec2020, new Transfer.Linear()), CGColorSpaceNames.ExtendedLinearItur_2020),
        (new(Gamut.Rec2020, Transfer.Pq.High), CGColorSpaceNames.Itur_2100_PQ),
        (new(Gamut.Rec2020, Transfer.Hlg.High), CGColorSpaceNames.Itur_2100_Hlg),
        (new(Gamut.DisplayP3, Transfer.Pq.High), CGColorSpaceNames.DisplayP3_PQ),
        (new(Gamut.DisplayP3, Transfer.Hlg.High), CGColorSpaceNames.DisplayP3_Hlg),
    ];

    public static IO<Unit> Write(PixelFrame frame, UTType type, NSString encodeRequest, int quality, FileMetadata metadata, Stream stream)
        => Write(frame, type, quality, metadata, stream, (image, properties, _, share) =>
            from data in use(static () => new NSMutableData())
            from destination in use(IO.lift(() => Optional(CGImageDestination.Create(data, type.Identifier, 1, new CGImageDestinationOptions()))
                .ToFin(Fault.Of(ImagingReason.Unsupported, type.Identifier))))
            from added in IO.lift(fun(() => {
                properties[CGImageDestinationOptionsKeys.EncodeRequest] = encodeRequest;
                destination.AddImage(image, new CGImageDestinationOptions(properties) { LossyCompressionQuality = share });
            }))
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
            from display in use(IO.lift(() => Optional(CGColorSpace.CreateWithName(baseName)).ToFin(Fault.Of(ImagingReason.Unsupported, baseName))))
            from context in use(static () => CIContext.Create())
            from key in IO.lift(s_hdrImage.Value)
            from settings in use(() => new NSMutableDictionary { [key] = hdr })
            let options = new CIImageRepresentationOptions(settings) { LossyCompressionQuality = share }
            from encoded in use(IO.lift(() => (container == GainMapContainer.Heic
                ? Optional(CIFormat.Rgba8.GetConstant()).ToFin(Fault.Of(ImagingReason.Unsupported, CIFormat.Rgba8))
                    .Map(format => Optional(context.GetHeifRepresentation(tagged, (CIFormat)format, display, options)))
                : Optional(context.GetJpegRepresentation(tagged, display, options)))
                .Bind(result => result.ToFin(Fault.Of(ImagingReason.Refused, container)))))
            select encoded);

    private static IO<Unit> Write(
        PixelFrame frame, UTType type, int quality, FileMetadata metadata, Stream stream, Func<CGImage, NSMutableDictionary, ColorEncoding, float, IO<NSData>> encode)
        => (from _ in IO.lift(Fault.Unless(quality >= RasterCodec.Jpeg.Qualities.Low && quality <= RasterCodec.Jpeg.Qualities.High, ImagingReason.Range, quality))
            from encoding in IO.lift(frame.Content.Encoding.ToFin(Fault.Of(ImagingReason.Unsupported, frame.Content)))
            from named in IO.lift(s_spaces.Find(row => row.Encoding == encoding).ToFin(Fault.Of(ImagingReason.Unsupported, encoding)))
            from space in use(IO.lift(() => Optional(CGColorSpace.CreateWithName(named.Space)).ToFin(Fault.Of(ImagingReason.Unsupported, encoding))))
            let bytes = GC.AllocateUninitializedArray<byte>(checked(frame.Extent.Width * frame.Extent.Height * Unsafe.SizeOf<Vector4>()))
            from copied in IO.lift(fun(() => frame.CopyTo(bytes.AsMemory().Cast<byte, Vector4>(), AlphaConvention.Associated)))
            from provider in use(() => new CGDataProvider(bytes))
            from image in use(() => new CGImage(
                Headroom(encoding, MemoryMarshal.Cast<byte, float>(bytes)), frame.Extent.Width, frame.Extent.Height, 8 * sizeof(float), 8 * Unsafe.SizeOf<Vector4>(),
                frame.Extent.Width * Unsafe.SizeOf<Vector4>(), space,
                CGBitmapFlags.FloatComponents | CGBitmapFlags.PremultipliedLast | (BitConverter.IsLittleEndian ? CGBitmapFlags.ByteOrder32Little : CGBitmapFlags.ByteOrder32Big),
                provider, decode: null, shouldInterpolate: false, CGColorRenderingIntent.Default))
            from properties in Properties(metadata)
            from data in encode(image, properties, encoding, (float)(quality / RasterCodec.Jpeg.Qualities.High))
            from encoded in use(data.AsStream)
            from written in IO.liftAsync(environment => encoded.CopyToAsync(stream, environment.Token).ToUnit())
            select written)
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, (type.Identifier, frame.Extent), inner: error)));

    private static IO<NSMutableDictionary> Properties(FileMetadata metadata)
        => from properties in use(static () => new NSMutableDictionary())
           from tiff in use(static () => new NSMutableDictionary())
           from exif in use(static () => new NSMutableDictionary())
           from description in IO.lift(metadata.Description)
           from populated in IO.lift(fun(() => {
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
                   using NSNumber density = NSNumber.FromDouble(value);
                   properties[ImageIO.CGImageProperties.DPIWidth] = density;
                   properties[ImageIO.CGImageProperties.DPIHeight] = density;
               });
               properties[ImageIO.CGImageProperties.TIFFDictionary] = tiff;
               properties[ImageIO.CGImageProperties.ExifDictionary] = exif;
           }))
           select properties;

    private static float Headroom(ColorEncoding encoding, ReadOnlySpan<float> samples)
        => encoding.Transfer switch {
            Transfer.Linear => float.Max(1f, TensorPrimitives.Max(samples)),
            Transfer.Gamma or Transfer.Pq or Transfer.Hlg or Transfer.AcesCc or Transfer.Log =>
                (float)(encoding.Transfer.Range.MaxLuminance / encoding.Transfer.Range.WhiteLuminance),
        };
}
