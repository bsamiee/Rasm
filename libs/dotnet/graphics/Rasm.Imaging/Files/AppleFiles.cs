using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CoreGraphics;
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

    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);
    private static readonly CGBitmapFlags s_bitmap = CGBitmapFlags.FloatComponents | CGBitmapFlags.PremultipliedLast
        | (BitConverter.IsLittleEndian ? CGBitmapFlags.ByteOrder32Little : CGBitmapFlags.ByteOrder32Big);

    internal static Seq<string> Extensions()
        => toSeq(CGImageSource.TypeIdentifiers).Choose(static identifier => Optional(identifier).Bind(static held => Optional(UTType.CreateFromIdentifier(held)))
            .Filter(static type => type.ConformsTo(UTTypes.Image)).Bind(static type => Optional(type.PreferredFilenameExtension)).Map(static extension => $".{extension}")).Strict();

    // --- [READING]

    internal static IO<Option<PixelFrame>> Expanded(ImageBytes bytes, string name)
        => Opened(bytes).Bind(original => IO.lift(() => {
            using NSDictionary options = new CIImageInitializationOptions { AuxiliaryHdrGainMap = true }.Dictionary;
            using CIImage? gain = original.Image(options);
            return gain is not null;
        }).Bind(gain => gain ? Formed(original, name).Map(Some) : IO.pure(Option<PixelFrame>.None))).Bracket();

    internal static IO<PixelFrame> Decoded(ImageBytes bytes, string name, bool values)
        => values ? Plain(bytes, name).Map(static frame => frame.As(new PixelContent.Values()))
            : Expanded(bytes, name).Bind(expanded => expanded.Match(Some: IO.pure, None: () => Plain(bytes, name)));

    private static IO<PixelFrame> Plain(ImageBytes bytes, string name)
        => Sourced(bytes, name, static source =>
            from settings in use(static () => new CIImageInitializationOptions { ApplyOrientationProperty = true }.Dictionary)
            from image in use(() => new CIImage(source, source.GetPrimaryImageIndex(), settings))
            let encoding = image.ContentHeadroom > 1f ? s_light : ColorEncoding.Srgb
            from space in use(IO.lift(() => AppleColorSpaces.Of(encoding)))
            from frame in image.ToFrame(new PixelContent.Colors(AlphaConvention.Associated, encoding), space)
            select frame);

    internal static IO<FileMetadata> Described(ImageBytes bytes, string name)
        => Sourced(bytes, name, source =>
            from properties in use(IO.lift(() => Optional(source.CopyProperties(dict: null, (int)source.GetPrimaryImageIndex())).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
            let tiff = properties[ImageIO.CGImageProperties.TIFFDictionary] as NSDictionary
            let exif = properties[ImageIO.CGImageProperties.ExifDictionary] as NSDictionary
            select FileMetadata.Of(
                Text(tiff?[ImageIO.CGImageProperties.TIFFSoftware]),
                [(Text(exif?[ImageIO.CGImageProperties.ExifDateTimeOriginal]), Text(exif?[ImageIO.CGImageProperties.ExifOffsetTimeOriginal])),
                    (Text(tiff?[ImageIO.CGImageProperties.TIFFDateTime]), Text(exif?[ImageIO.CGImageProperties.ExifOffsetTime]))],
                Optional(properties[ImageIO.CGImageProperties.DPIWidth] as NSNumber).Map(static width => width.DoubleValue),
                Text(tiff?[ImageIO.CGImageProperties.TIFFImageDescription]).ToSeq().Bind(FileMetadata.Fielded)));

    private static Option<string> Text(NSObject? value) => Optional(value?.ToString());

    private static IO<PixelFrame> Formed(Original original, string name)
        => from key in IO.lift(static () => CoreImageFrames.Key("kCIImageExpandToHDR"))
           from settings in use(() => new NSMutableDictionary { [key] = NSNumber.FromBoolean(value: true) })
           let options = new CIImageInitializationOptions(settings) { ApplyOrientationProperty = true }
           from image in use(IO.lift(() => Optional(original.Image(options.Dictionary)).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
           from space in use(IO.lift(static () => AppleColorSpaces.Of(s_light)))
           from frame in image.ToFrame(new PixelContent.Colors(AlphaConvention.Associated, s_light), space)
           select frame;

    private static IO<T> Sourced<T>(ImageBytes bytes, string name, Func<CGImageSource, IO<T>> read)
        => (from original in Opened(bytes)
            from source in use(IO.lift(() => Optional(original.Source()).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
            from held in IO.lift(Fault.Unless(source.ImageCount > 0, ImagingReason.UnknownFormat, name))
            from value in read(source)
            select value).Bracket();

    private static IO<Original> Opened(ImageBytes bytes)
        => bytes switch {
            FileStream file => use(() => NSUrl.FromFilename(file.Name)).Map(static address => new Original(options => CIImage.FromUrl(address, options), () => CGImageSource.FromUrl(address))),
            ReadOnlyMemory<byte> data => use(() => CoreImageFrames.Copied(data.Span)).Map(static held => new Original(options => CIImage.FromData(held, options), () => CGImageSource.FromData(held))),
        };

    // --- [WRITING]

    internal static IO<Unit> Written(ImageFile.Heic file, FileMetadata metadata, Stream stream)
        => Encoded(file.Pixels, UTTypes.Heic, file.Quality, metadata, stream, (image, properties, _, share) =>
            from data in use(static () => new NSMutableData())
            from destination in use(IO.lift(() => Optional(CGImageDestination.Create(data, UTTypes.Heic.Identifier, 1)).ToFin(Fault.Of(ImagingReason.Unsupported, UTTypes.Heic.Identifier))))
            from added in IO.lift(() => {
                properties[CGImageDestinationOptionsKeys.EncodeRequest]
                    = file.Depth == OutputDepth.UInt10 ? CGImageDestinationOptionsKeys.EncodeToIsoHdr : CGImageDestinationOptionsKeys.EncodeToSdr;
                destination.AddImage(image, new CGImageDestinationOptions(properties) { LossyCompressionQuality = share });
            })
            from closed in IO.lift(() => Fault.Unless(destination.Close(), ImagingReason.Refused, UTTypes.Heic.Identifier))
            select (NSData)data);

    internal static IO<Unit> Written(ImageFile.GainMap file, FileMetadata metadata, Stream stream)
        => IO.lift(Fault.Unless(file.Container == ImageFormat.Heic || file.Container == ImageFormat.Jpeg, ImagingReason.Unsupported, file.Container))
            .Bind(_ => Encoded(file.Pixels, file.Container == ImageFormat.Heic ? UTTypes.Heic : UTTypes.Jpeg, file.Quality, metadata, stream, (image, properties, encoding, share) =>
                from light in use(() => new CIImage(image))
                from tone in use(() => new CIToneMapHeadroom { InputImage = light, TargetHeadroom = 1f })
                from standard in use(IO.lift(() => Optional(tone.OutputImage).ToFin(Fault.Of(ImagingReason.Refused, nameof(CIToneMapHeadroom)))))
                from tagged in use(() => standard.CreateBySettingProperties(properties))
                from display in use(IO.lift(() => AppleColorSpaces.Named(encoding.Gamut == Gamut.Rec2020 ? CGColorSpaceNames.ItuR_2020
                    : encoding.Gamut == Gamut.DisplayP3 ? CGColorSpaceNames.DisplayP3 : CGColorSpaceNames.Srgb)))
                from context in IO.lift(static () => CoreImageFrames.Context)
                from key in IO.lift(static () => CoreImageFrames.Key("kCIImageRepresentationHDRImage"))
                from settings in use(() => new NSMutableDictionary { [key] = light })
                let options = new CIImageRepresentationOptions(settings) { LossyCompressionQuality = share }
                from encoded in use(IO.lift(() => file.Container == ImageFormat.Heic
                    ? Optional(CIFormat.Rgba8.GetConstant()).ToFin(Fault.Of(ImagingReason.Unsupported, CIFormat.Rgba8))
                        .Bind(format => Optional(context.GetHeifRepresentation(tagged, (CIFormat)format, display, options)).ToFin(Fault.Of(ImagingReason.Refused, file.Container)))
                    : Optional(context.GetJpegRepresentation(tagged, display, options)).ToFin(Fault.Of(ImagingReason.Refused, file.Container))))
                select encoded));

    private static IO<Unit> Encoded(PixelStream pixels, UTType type, int quality, FileMetadata metadata, Stream stream,
        Func<CGImage, NSMutableDictionary, ColorEncoding, float, IO<NSData>> encode)
        => (from ranged in IO.lift(Fault.Unless(quality >= JpegCodec.Qualities.Low && quality <= JpegCodec.Qualities.High, ImagingReason.Range, quality))
            from encoding in IO.lift(pixels.Content.Encoding.ToFin(Fault.Of(ImagingReason.Unsupported, pixels.Content)))
            from space in use(IO.lift(() => AppleColorSpaces.Of(encoding)))
            from frame in pixels.Covering(pixels.Window)
            from bytes in use(IO.lift(() => frame.Read(AlphaConvention.Associated, CoreImageFrames.Copied)))
            from provider in use(() => new CGDataProvider(bytes))
            from bitmap in use(() => new CGImage(frame.Extent.Width, frame.Extent.Height, 8 * sizeof(float), 8 * Unsafe.SizeOf<Vector4>(),
                CoreImageFrames.RowBytes(frame.Extent), space, s_bitmap, provider, decode: null, shouldInterpolate: false, CGColorRenderingIntent.Default))
            from image in space.UsesExtendedRange || space.UsesItur2100TF
                ? use(IO.lift(() => Optional(bitmap.CopyWithCalculatedHdrStats()).ToFin(Fault.Of(ImagingReason.Refused, encoding))))
                : IO.pure(bitmap)
            from properties in Properties(metadata)
            from data in encode(image, properties, encoding, (float)(quality / JpegCodec.Qualities.High))
            from encoded in use(data.AsStream)
            from written in IO.liftAsync(environment => encoded.CopyToAsync(stream, environment.Token).ToUnit())
            select written)
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, (type.Identifier, pixels.Extent), inner: error)));

    private static IO<NSMutableDictionary> Properties(FileMetadata metadata)
        => from properties in use(static () => new NSMutableDictionary())
           from description in IO.lift(metadata.Description)
           from populated in IO.lift(() => {
               using NSMutableDictionary tiff = new();
               using NSMutableDictionary exif = new();
               metadata.Software.Iter(value => new CGImagePropertiesTiff(tiff).Software = value);
               description.Iter(value => {
                   using NSString text = new(value);
                   tiff[ImageIO.CGImageProperties.TIFFImageDescription] = text;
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
