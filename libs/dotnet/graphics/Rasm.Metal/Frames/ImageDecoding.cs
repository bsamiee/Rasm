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
        => layer.IsSome ? ImageFile.Read(path, layer) : Expanded(path).Bind(expanded => expanded.Match(
            Some: static frame => IO.pure(frame),
            None: () => ImageFile.Read(path) | @catch(Unknown, _ => FromSource(path, source => Decoded(source, path)))));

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
        => FromUrl(path, address => IO.lift(() => Optional(CIImage.FromUrl(address, new CIImageInitializationOptions { AuxiliaryHdrGainMap = true })))
            .Bind(gain => gain.Traverse(map => use(() => map).Bind(_ => Formed(address, path))).As()));

    private static IO<T> FromUrl<T>(string path, Func<NSUrl, IO<T>> read)
        => use(() => NSUrl.FromFilename(path)).Bind(read).Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<T>(Fault.Contextualize(error, ImagingReason.Unreadable, path)));

    private static IO<PixelFrame> Formed(NSUrl address, string path)
        => from key in IO.lift(ExpandToHdr.Value)
           from settings in use(() => new NSMutableDictionary { [key] = NSNumber.FromBoolean(value: true) })
           from image in use(IO.lift(() => Optional(CIImage.FromUrl(address, new CIImageInitializationOptions(settings) { ApplyOrientationProperty = true }))
               .ToFin(Fault.Of(ImagingReason.Unreadable, path))))
           from context in IO.lift(s_context.Value)
           from light in IO.lift(AppleColorSpaces.LinearSrgb.Value)
           from extent in IO.lift(PixelExtent.Validated((int)image.Extent.Width, (int)image.Extent.Height))
           from format in IO.lift(Optional(CIFormat.Rgbaf.GetConstant()).ToFin(Fault.Of(ImagingReason.Unsupported, CIFormat.Rgbaf)))
           select new PixelFrame(default, extent, extent, new PixelContent.Colors(AlphaConvention.Associated, ColorMetadata.LinearSrgb.Encoding),
               block => {
                   fixed (float* data = block)
                       context.RenderToBitmap(image, (nint)data, extent.Width * sizeof(Vector4), image.Extent, format, light);
               });

    private static IO<PixelFrame> Decoded(CGImageSource source, string path)
        => from image in use(IO.lift(() => Optional(source.CreateThumbnail((int)source.GetPrimaryImageIndex(), new CGImageThumbnailOptions {
            CreateThumbnailFromImageAlways = true, CreateThumbnailWithTransform = true, ShouldAllowFloat = true,
        })).ToFin(Fault.Of(ImagingReason.Unreadable, path))))
           from space in IO.lift(AppleColorSpaces.Srgb.Value)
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
