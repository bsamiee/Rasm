using System.Numerics;
using System.Runtime.InteropServices;
using CoreGraphics;
using Foundation;
using ImageIO;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.ImageIO;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Decoding {
    public static IO<PixelFrame> Read(string path, Option<string> layer = default) =>
        ImageFile.Read(path, layer)
        | @catch(static error => error.Filter<Fault<ImagingReason>>().Head is Fault<ImagingReason> fault && fault.Reason == ImagingReason.UnknownFormat, _ => Decoded(path));

    private static IO<PixelFrame> Decoded(string path) =>
        (from source in use(IO.lift(() => Optional(CGImageSource.FromUrl(NSUrl.FromFilename(path))).ToFin(Fault.Of(ImagingReason.Unreadable, path))))
         from held in IO.lift(Fault.Unless(source.ImageCount > 0, ImagingReason.UnknownFormat, path))
         from image in use(IO.lift(() => Optional(source.CreateThumbnail((int)source.GetPrimaryImageIndex(), new CGImageThumbnailOptions {
             CreateThumbnailFromImageAlways = true, CreateThumbnailWithTransform = true, ShouldAllowFloat = true,
         })).ToFin(Fault.Of(ImagingReason.Unreadable, path))))
         let working = CGColorSpaceNames.ExtendedSrgb
         from space in use(IO.lift(() => Optional(CGColorSpace.CreateWithName(working.ToString())).ToFin(Fault.Of(ImagingReason.Missing, working))))
         from extent in IO.lift(PixelExtent.Validated((int)image.Width, (int)image.Height))
         select new PixelFrame(default, extent, extent, block => Drawn(image, space, extent, block)))
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<PixelFrame>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    private static unsafe void Drawn(CGImage image, CGColorSpace space, PixelExtent extent, Span<float> block) {
        fixed (float* data = block) {
            using CGBitmapContext context = new((nint)data, extent.Width, extent.Height, 8 * sizeof(float), extent.Width * sizeof(Vector4), space,
                CGBitmapFlags.FloatComponents | CGBitmapFlags.PremultipliedLast | (BitConverter.IsLittleEndian ? CGBitmapFlags.ByteOrder32Little : CGBitmapFlags.ByteOrder32Big));
            context.SetBlendMode(CGBlendMode.Copy);
            context.DrawImage(new CGRect(0, 0, extent.Width, extent.Height), image);
        }
        ImageFile.Unassociated(MemoryMarshal.Cast<float, Vector4>(block));
    }
}
