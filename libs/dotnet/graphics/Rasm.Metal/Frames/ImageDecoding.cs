using System.Numerics;
using CoreGraphics;
using CoreImage;
using Foundation;
using ImageIO;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ImageDecoding {
    internal static readonly HeldResource<CGColorSpace> s_space = new(static () => (
        from profile in IO.lift(static () => ColorEncoding.Srgb.Icc().ToFin(Fault.Of(ImagingReason.Unsupported, ColorEncoding.Srgb.Transfer)))
        from data in use(() => NSData.FromArray(profile.ToByteArray()))
        from read in use(IO.lift(() => Optional(CGColorSpace.CreateIccData(data)).ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CGColorSpace.CreateIccData)))))
        from space in IO.lift(() => Optional(read.CreateExtended()).ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CGColorSpace.CreateExtended))))
        select space).Bracket().RunSafe());

    internal static readonly HeldResource<CGColorSpace> s_light = new(static () =>
        Optional(CGColorSpace.CreateWithName(CGColorSpaceNames.ExtendedLinearSrgb)).ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CGColorSpaceNames.ExtendedLinearSrgb))));

    private static readonly HeldResource<CIContext> s_context = new(static () => Optional(CIContext.Create()).ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CIContext))));

    internal static HeldResource<NSString> ExpandToHdr { get; } = new(static () => CoreImageKey("kCIImageExpandToHDR"));

    internal static Fin<NSString> CoreImageKey(string symbol) {
        nint library = Dlfcn.dlopen(Constants.CoreImageLibrary, 0);
        try {
            return (library is not 0 ? Optional(Dlfcn.GetStringConstant(library, symbol)) : None)
                .ToFin(Fault.Of(ImagingReason.Unsupported, symbol));
        } finally {
            ignore(library is not 0 ? Dlfcn.dlclose(library) : 0);
        }
    }

    public static IO<PixelFrame> Read(string path, Option<string> layer = default)
        => Expanded(path).Bind(expanded => expanded.Match(
            Some: static frame => IO.pure(frame),
            None: () => ImageFile.Read(path, layer) | @catch(Unknown, _ => FromSource(path, source => Decoded(source, path)))));

    public static IO<FileMetadata> Metadata(string path)
        => ImageFile.Metadata(path) | @catch(Unknown, _ => FromSource(path, source =>
            from properties in use(IO.lift(() => Optional(source.CopyProperties(dict: null, (int)source.GetPrimaryImageIndex()))
                .ToFin(Fault.Of(ImagingReason.Unreadable, path))))
            let tiff = properties[ImageIO.CGImageProperties.TIFFDictionary] as NSDictionary
            let exif = properties[ImageIO.CGImageProperties.ExifDictionary] as NSDictionary
            let stamp = Optional(exif?[ImageIO.CGImageProperties.ExifDateTimeOriginal]?.ToString() ?? tiff?[ImageIO.CGImageProperties.TIFFDateTime]?.ToString())
            let zone = Optional(exif?[ImageIO.CGImageProperties.ExifOffsetTimeOriginal]?.ToString() ?? exif?[ImageIO.CGImageProperties.ExifOffsetTime]?.ToString())
            select new FileMetadata(
                Optional(tiff?[ImageIO.CGImageProperties.TIFFSoftware]?.ToString()),
                from local in stamp from offset in zone.Bind(FileMetadata.Zoned) from created in FileMetadata.Stamped(local, offset) select created,
                Optional(properties[ImageIO.CGImageProperties.DPIWidth] as NSNumber).Map(static width => width.DoubleValue),
                Map<string, string>().AddOrUpdateRange(Optional(tiff?[ImageIO.CGImageProperties.TIFFImageDescription]?.ToString()).ToSeq().Bind(FileMetadata.Fielded)))));

    private static bool Unknown(Error error)
        => !error.FoldM(static leaf => guard<Seq>(leaf is Fault<ImagingReason> fault && fault.Reason == ImagingReason.UnknownFormat)).As().IsEmpty;

    private static IO<T> FromSource<T>(string path, Func<CGImageSource, IO<T>> read)
        => (from address in use(() => NSUrl.FromFilename(path))
            from source in use(IO.lift(() => Optional(CGImageSource.FromUrl(address)).ToFin(Fault.Of(ImagingReason.Unreadable, path))))
            from held in IO.lift(Fault.Unless(source.ImageCount > 0, ImagingReason.UnknownFormat, path))
            from value in read(source)
            select value).Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<T>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    private static IO<Option<PixelFrame>> Expanded(string path)
        => (from address in use(() => NSUrl.FromFilename(path))
            from gain in IO.lift(() => Optional(CIImage.FromUrl(address, new CIImageInitializationOptions { AuxiliaryHdrGainMap = true })))
            from frame in gain.Traverse(map => use(() => map).Bind(_ => Formed(address, path))).As()
            select frame)
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<Option<PixelFrame>>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    private static IO<PixelFrame> Formed(NSUrl address, string path)
        => from enabled in use(static () => NSNumber.FromBoolean(value: true))
           from key in IO.lift(ExpandToHdr.Value)
           from settings in use(() => new NSMutableDictionary { [key] = enabled })
           from image in use(IO.lift(() => Optional(CIImage.FromUrl(address, new CIImageInitializationOptions(settings) { ApplyOrientationProperty = true }))
               .ToFin(Fault.Of(ImagingReason.Unreadable, path))))
           from context in IO.lift(s_context.Value)
           from light in IO.lift(s_light.Value)
           from extent in IO.lift(PixelExtent.Validated((int)image.Extent.Width, (int)image.Extent.Height))
           from format in IO.lift(Optional(CIFormat.Rgbaf.GetConstant()).ToFin(Fault.Of(ImagingReason.Unsupported, CIFormat.Rgbaf)))
           select new PixelFrame(default, extent, extent, new PixelContent.Colors(AlphaConvention.Associated, new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear())),
               block => {
                   fixed (float* data = block)
                       context.RenderToBitmap(image, (nint)data, extent.Width * sizeof(Vector4), image.Extent, format, light);
               });

    private static IO<PixelFrame> Decoded(CGImageSource source, string path)
        => from image in use(IO.lift(() => Optional(source.CreateThumbnail((int)source.GetPrimaryImageIndex(), new CGImageThumbnailOptions {
            CreateThumbnailFromImageAlways = true, CreateThumbnailWithTransform = true, ShouldAllowFloat = true,
        })).ToFin(Fault.Of(ImagingReason.Unreadable, path))))
           from space in IO.lift(s_space.Value)
           from extent in IO.lift(PixelExtent.Validated((int)image.Width, (int)image.Height))
           select new PixelFrame(default, extent, extent, new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.Srgb), block => Drawn(image, space, extent, block));

    private static void Drawn(CGImage image, CGColorSpace space, PixelExtent extent, Span<float> block) {
        fixed (float* data = block) {
            using CGBitmapContext context = new((nint)data, extent.Width, extent.Height, 8 * sizeof(float), extent.Width * sizeof(Vector4), space,
                CGBitmapFlags.FloatComponents | CGBitmapFlags.PremultipliedLast | (BitConverter.IsLittleEndian ? CGBitmapFlags.ByteOrder32Little : CGBitmapFlags.ByteOrder32Big));
            context.SetBlendMode(CGBlendMode.Copy);
            context.DrawImage(new CGRect(0, 0, extent.Width, extent.Height), image);
        }
    }
}
