using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CoreGraphics;
using Foundation;
using ImageIO;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using UniformTypeIdentifiers;

namespace Rasm.Metal.Frames;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GainMapContainer {
    public static readonly GainMapContainer Heic = new(UTTypes.Heic);
    public static readonly GainMapContainer Jpeg = new(UTTypes.Jpeg);

    private GainMapContainer(UTType type) : this(type.Identifier, $".{type.PreferredFilenameExtension}") { }

    public string Extension { get; }
}

public sealed record GainMapImage(PixelFrame Frame, GainMapContainer Container, int Quality) {
    private static readonly Seq<(ColorEncoding Encoding, NSString Space)> s_spaces = [
        (new(Gamut.StandardRgb, new Transfer.Linear()), CGColorSpaceNames.ExtendedLinearSrgb),
        (new(Gamut.DisplayP3, new Transfer.Linear()), CGColorSpaceNames.ExtendedLinearDisplayP3),
        (new(Gamut.Rec2020, new Transfer.Linear()), CGColorSpaceNames.ExtendedLinearItur_2020),
        (new(Gamut.Rec2020, Transfer.Pq.High), CGColorSpaceNames.Itur_2100_PQ),
        (new(Gamut.Rec2020, Transfer.Hlg.High), CGColorSpaceNames.Itur_2100_Hlg),
        (new(Gamut.DisplayP3, Transfer.Pq.High), CGColorSpaceNames.DisplayP3_PQ),
        (new(Gamut.DisplayP3, Transfer.Hlg.High), CGColorSpaceNames.DisplayP3_Hlg),
    ];

    public IO<Unit> Write(FileMetadata metadata, Stream stream)
        => (from _ in IO.lift(Fault.Unless(Quality >= RasterCodec.Jpeg.Qualities.Low && Quality <= RasterCodec.Jpeg.Qualities.High, ImagingReason.Range, Quality))
            from encoding in IO.lift(Frame.Content.Encoding.ToFin(Fault.Of(ImagingReason.Unsupported, Frame.Content)))
            from named in IO.lift(s_spaces.Find(row => row.Encoding == encoding).ToFin(Fault.Of(ImagingReason.Unsupported, encoding)))
            from space in use(IO.lift(() => Optional(CGColorSpace.CreateWithName(named.Space)).ToFin(Fault.Of(ImagingReason.Unsupported, encoding))))
            let bytes = GC.AllocateUninitializedArray<byte>(checked(Frame.Extent.Width * Frame.Extent.Height * Unsafe.SizeOf<Vector4>()))
            from copied in IO.lift(fun(() => Frame.CopyTo(bytes.AsMemory().Cast<byte, Vector4>(), AlphaConvention.Associated)))
            from provider in use(() => new CGDataProvider(bytes))
            from image in use(() => new CGImage(
                Headroom(encoding, MemoryMarshal.Cast<byte, float>(bytes)), Frame.Extent.Width, Frame.Extent.Height, 8 * sizeof(float), 8 * Unsafe.SizeOf<Vector4>(),
                Frame.Extent.Width * Unsafe.SizeOf<Vector4>(), space,
                CGBitmapFlags.FloatComponents | CGBitmapFlags.PremultipliedLast | (BitConverter.IsLittleEndian ? CGBitmapFlags.ByteOrder32Little : CGBitmapFlags.ByteOrder32Big),
                provider, decode: null, shouldInterpolate: false, CGColorRenderingIntent.Default))
            from data in use(static () => new NSMutableData())
            from destination in use(IO.lift(() => Optional(CGImageDestination.Create(data, Container.Key, 1, new CGImageDestinationOptions())).ToFin(Fault.Of(ImagingReason.Unsupported, Container))))
            from request in use(static () => new NSMutableDictionary { [CGImageDestinationOptionsKeys.EncodeRequest] = CGImageDestinationOptionsKeys.EncodeToIsoGainmap })
            from tiff in use(static () => new NSMutableDictionary())
            from exif in use(static () => new NSMutableDictionary())
            from added in IO.lift(fun(() => {
                CGImagePropertiesTiff tags = new(tiff);
                metadata.Software.Iter(value => tags.Software = value);
                metadata.Description.Iter(value => {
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
                    request[ImageIO.CGImageProperties.DPIWidth] = density;
                    request[ImageIO.CGImageProperties.DPIHeight] = density;
                });
                destination.AddImage(image, new CGImageDestinationOptions(request) {
                    LossyCompressionQuality = (float)(Quality / RasterCodec.Jpeg.Qualities.High),
                    TiffDictionary = tags,
                    ExifDictionary = new CGImagePropertiesExif(exif),
                });
            }))
            from closed in IO.lift(() => Fault.Unless(destination.Close(), ImagingReason.Refused, Container))
            from encoded in use(data.AsStream)
            from written in IO.liftAsync(environment => encoded.CopyToAsync(stream, environment.Token).ToUnit())
            select written)
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, (Container, Frame.Extent), inner: error)));

    private static float Headroom(ColorEncoding encoding, ReadOnlySpan<float> samples)
        => encoding.Transfer switch {
            Transfer.Linear => float.Max(1f, TensorPrimitives.Max(samples)),
            Transfer.Gamma or Transfer.Pq or Transfer.Hlg or Transfer.AcesCc or Transfer.Log => (float)(encoding.Transfer.Range.MaxLuminance / encoding.Transfer.Range.WhiteLuminance),
        };
}
