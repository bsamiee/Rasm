using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CoreGraphics;
using CoreImage;
using Egami.Colors;
using Foundation;
using ImageIO;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using UniformTypeIdentifiers;
using Wacton.Unicolour;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos26.0")]
internal static class AppleFiles {
    private sealed record Original(Func<NSDictionary, CIImage?> Image, Func<CGImageSource?> Source);

    internal static Seq<string> Extensions()
        => toSeq(CGImageSource.TypeIdentifiers).Choose(static identifier => Optional(identifier).Bind(static held => Optional(UTType.CreateFromIdentifier(held)))
            .Filter(static type => type.ConformsTo(UTTypes.Image)).Bind(static type => Optional(type.PreferredFilenameExtension)).Map(static extension => $".{extension}")).Strict();

    // --- [READING]

    internal static IO<OpenedImage> Image(ImageBytes bytes, string name, Option<FileMetadata> known)
        => from original in Opened(bytes)
           from metadata in known.Match(Some: IO.pure, None: () => Described(original, name))
           from expands in IO.lift(() => {
               using NSDictionary options = new CIImageInitializationOptions { AuxiliaryHdrGainMap = true }.Dictionary;
               using CIImage? gain = original.Image(options);
               return gain is not null;
           })
           select OpenedImage.Flat(metadata, reading => reading.Values
               ? Pixels(original, name, expanded: false).Map(static pixels => pixels.As(new PixelContent.Values())) : Pixels(original, name, expands)) with {
               Standard = Some(Pixels(original, name, expanded: false)).Filter(_ => expands),
           };

    private static IO<PixelStream> Pixels(Original original, string name, bool expanded)
        => from key in IO.lift(static () => CoreImageFrames.Key("kCIImageExpandToHDR"))
           from settings in use(() => expanded ? new NSMutableDictionary { [key] = NSNumber.FromBoolean(value: true) } : new NSMutableDictionary())
           from plain in use(static () => new NSDictionary())
           from stored in use(IO.lift(() => Optional(original.Image(plain)).ToFin(Fault.Of(ImagingReason.Unreadable, name))))
           from image in use(IO.lift(() => Optional(original.Image(new CIImageInitializationOptions(settings) { ApplyOrientationProperty = true }.Dictionary))
               .ToFin(Fault.Of(ImagingReason.Unreadable, name))))
           let gamut = stored.ColorSpace is { IsWideGamutRgb: true } ? Gamut.DisplayP3 : Gamut.StandardRgb
           let encoding = expanded || image.ContentHeadroom > 1f ? ColorEncoding.Linear(gamut) : new ColorEncoding(gamut, Transfer.Gamma.Srgb)
           from space in use(IO.lift(() => AppleColorSpaces.Of(encoding)))
           from extent in IO.lift(PixelExtent.Validated((int)image.Extent.Width, (int)image.Extent.Height))
           let content = new PixelContent.Colors(AlphaConvention.Associated, encoding) { Headroom = float.Max(1f, image.ContentHeadroom) }
           select PixelStream.Declared(extent, content) with { Read = region => image.ToFrame(content, space, region) };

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
                Text(tiff?[ImageIO.CGImageProperties.TIFFImageDescription]).ToSeq().Bind(FileMetadata.Fielded))).Bracket();

    private static Option<string> Text(NSObject? value) => Optional(value?.ToString());

    private static IO<Original> Opened(ImageBytes bytes)
        => bytes switch {
            FileStream file => use(() => NSUrl.FromFilename(file.Name)).Map(static address => new Original(options => CIImage.FromUrl(address, options), () => CGImageSource.FromUrl(address))),
            ReadOnlyMemory<byte> data => use(() => CoreImageFrames.Copied(data.Span)).Map(static held => new Original(options => CIImage.FromData(held, options), () => CGImageSource.FromData(held))),
        };

    // --- [WRITING]

    [Description("Linear light of 1 is reference white to ImageIO, and shows at the luminance BT.2408 gives that")]
    internal static IO<Unit> Written(ImageFile.Heic file, FileMetadata metadata, Stream stream) {
        (PixelStream pixels, IO<FileMetadata> levelled) = file.Pixels.Metered(metadata, file.Depth == OutputDepth.UInt10 ? Some(DynamicRange.High.WhiteLuminance) : None);
        return Encoded(pixels, file.Quality, metadata, levelled.Map(RasterFiles.Levels), stream, (image, properties, _, share) =>
            from data in use(static () => new NSMutableData())
            from destination in use(IO.lift(() => Optional(CGImageDestination.Create(data, UTTypes.Heic.Identifier, 1)).ToFin(Fault.Of(ImagingReason.Unsupported, UTTypes.Heic.Identifier))))
            from added in IO.lift(() => {
                properties[CGImageDestinationOptionsKeys.EncodeRequest]
                    = file.Depth == OutputDepth.UInt10 ? CGImageDestinationOptionsKeys.EncodeToIsoHdr : CGImageDestinationOptionsKeys.EncodeToSdr;
                destination.AddImage(image, new CGImageDestinationOptions(properties) { LossyCompressionQuality = share });
            })
            from closed in IO.lift(() => Fault.Unless(destination.Close(), ImagingReason.Refused, UTTypes.Heic.Identifier))
            select (NSData)data);
    }

    internal static IO<Unit> Written(ImageFile.GainMap file, FileMetadata metadata, Stream stream)
        => Encoded(file.Pixels, file.Quality, metadata, IO.pure(Option<HdrMetadata>.None), stream, (image, properties, encoding, share) =>
            from light in use(() => new CIImage(image))
            from standard in file.Standard.Match(
                Some: stated => Shown(stated).Bind(static shown => use(() => new CIImage(shown.Image))),
                None: () => from tone in use(() => new CIToneMapHeadroom { InputImage = light, TargetHeadroom = 1f })
                            from mapped in use(IO.lift(() => Optional(tone.OutputImage).ToFin(Fault.Of(ImagingReason.Refused, nameof(CIToneMapHeadroom)))))
                            select mapped)
            from tagged in use(() => standard.CreateBySettingProperties(properties))
            from display in use(IO.lift(() => AppleColorSpaces.Named(encoding.Gamut == Gamut.Rec2020 ? CGColorSpaceNames.ItuR_2020
                : encoding.Gamut == Gamut.DisplayP3 ? CGColorSpaceNames.DisplayP3 : CGColorSpaceNames.Srgb)))
            from context in IO.lift(static () => CoreImageFrames.Context)
            from key in IO.lift(static () => CoreImageFrames.Key("kCIImageRepresentationHDRImage"))
            from settings in use(() => new NSMutableDictionary { [key] = light })
            let options = new CIImageRepresentationOptions(settings) { LossyCompressionQuality = share }
            from encoded in use(IO.lift(() => Optional(CIFormat.Rgba8.GetConstant()).ToFin(Fault.Of(ImagingReason.Unsupported, CIFormat.Rgba8))
                .Bind(format => Optional(context.GetHeifRepresentation(tagged, (CIFormat)format, display, options)).ToFin(Fault.Of(ImagingReason.Refused, file.Container)))))
            select encoded);

    private static IO<Unit> Encoded(PixelStream pixels, int quality, FileMetadata metadata, IO<Option<HdrMetadata>> levelled, Stream stream,
        Func<CGImage, NSMutableDictionary, ColorEncoding, float, IO<NSData>> encode)
        => (from shown in Shown(pixels)
            from properties in Properties(metadata)
            from data in encode(shown.Image, properties, shown.Encoding, (float)(quality / JpegCodec.Qualities.High))
            from levels in levelled
            from file in IO.lift(() => levels.Match(Some: held => HeifFiles.Levelled(data.ToArray(), held), None: () => Fin.Succ(data.ToArray())))
            from written in ImageFile.Sent(stream, file)
            select written)
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, (UTTypes.Heic.Identifier, pixels.Extent), inner: error)));

    private static IO<(CGImage Image, ColorEncoding Encoding)> Shown(PixelStream pixels)
        => from encoding in IO.lift(pixels.Content.Encoding.ToFin(Fault.Of(ImagingReason.Unsupported, pixels.Content)))
           from space in use(IO.lift(() => AppleColorSpaces.Of(encoding)))
           from frame in pixels.Covering(pixels.Window)
           from bytes in use(IO.lift(() => frame.Read(AlphaConvention.Associated, CoreImageFrames.Copied)))
           from provider in use(() => new CGDataProvider(bytes))
           from bitmap in use(() => new CGImage(frame.Extent.Width, frame.Extent.Height, 8 * sizeof(float), 8 * Unsafe.SizeOf<Vector4>(), CoreImageFrames.RowBytes(frame.Extent), space,
               CGBitmapFlags.FloatComponents | CGBitmapFlags.PremultipliedLast | CGBitmapFlags.ByteOrder32Little, provider, decode: null, shouldInterpolate: false, CGColorRenderingIntent.Default))
           from image in space.UsesExtendedRange || space.UsesItur2100TF
               ? use(IO.lift(() => Optional(bitmap.CopyWithCalculatedHdrStats()).ToFin(Fault.Of(ImagingReason.Refused, encoding))))
               : IO.pure(bitmap)
           select (image, encoding);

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
