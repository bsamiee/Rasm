using System.Numerics;
using CoreGraphics;
using Foundation;
using ImageIO;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ImageDecoding {
    private static readonly HeldResource<CGColorSpace> s_space = new(static () => (
        from profile in IO.lift(static () => ColorEncoding.Srgb.Icc(default).ToFin(Fault.Of(ImagingReason.Unsupported, ColorEncoding.Srgb.Transfer)))
        from data in use(() => NSData.FromArray(profile.ToByteArray()))
        from read in use(IO.lift(() => Optional(CGColorSpace.CreateIccData(data)).ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CGColorSpace.CreateIccData)))))
        from space in IO.lift(() => Optional(read.CreateExtended()).ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CGColorSpace.CreateExtended))))
        select space).Bracket().RunSafe());

    public static IO<PixelFrame> Read(string path, Option<string> layer = default)
        => ImageFile.Read(path, layer)
        | @catch(static error => error.Filter<Fault<ImagingReason>>().Head is Fault<ImagingReason> fault && fault.Reason == ImagingReason.UnknownFormat, _ => Decoded(path));

    private static IO<PixelFrame> Decoded(string path)
        => (from address in use(() => NSUrl.FromFilename(path))
            from source in use(IO.lift(() => Optional(CGImageSource.FromUrl(address)).ToFin(Fault.Of(ImagingReason.Unreadable, path))))
            from held in IO.lift(Fault.Unless(source.ImageCount > 0, ImagingReason.UnknownFormat, path))
            from image in use(IO.lift(() => Optional(source.CreateThumbnail((int)source.GetPrimaryImageIndex(), new CGImageThumbnailOptions {
                CreateThumbnailFromImageAlways = true, CreateThumbnailWithTransform = true, ShouldAllowFloat = true,
            })).ToFin(Fault.Of(ImagingReason.Unreadable, path))))
            from space in IO.lift(s_space.Value)
            from extent in IO.lift(PixelExtent.Validated((int)image.Width, (int)image.Height))
            select new PixelFrame(default, extent, extent, new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.Srgb), block => Drawn(image, space, extent, block)))
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<PixelFrame>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    private static void Drawn(CGImage image, CGColorSpace space, PixelExtent extent, Span<float> block) {
        fixed (float* data = block) {
            using CGBitmapContext context = new((nint)data, extent.Width, extent.Height, 8 * sizeof(float), extent.Width * sizeof(Vector4), space,
                CGBitmapFlags.FloatComponents | CGBitmapFlags.PremultipliedLast | (BitConverter.IsLittleEndian ? CGBitmapFlags.ByteOrder32Little : CGBitmapFlags.ByteOrder32Big));
            context.SetBlendMode(CGBlendMode.Copy);
            context.DrawImage(new CGRect(0, 0, extent.Width, extent.Height), image);
        }
    }
}
