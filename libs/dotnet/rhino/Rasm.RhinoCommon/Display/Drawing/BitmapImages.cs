using System.ComponentModel;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CoreGraphics;
using ObjCRuntime;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using SkiaSharp;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class BitmapImages {
    [Description("A picture as a screen shows it. What is brighter than white keeps its value")]
    public static Fin<SKImage> Of(PixelFrame picture)
        => picture.Straight.Converted(ColorEncoding.Srgb).Bind(static shown => {
            SKImageInfo info = new(shown.Size.Width, shown.Size.Height, SKColorType.RgbaF32, SKAlphaType.Unpremul, SKColorSpace.CreateSrgb());
            return Optional(SKImage.FromPixelCopy(info, MemoryMarshal.AsBytes(shown.Block), info.RowBytes)).ToFin(Fault.Of(RhinoReason.Unreadable, shown.Size));
        });

    public static IO<SKImage> Of(System.Drawing.Bitmap bitmap)
        => OperatingSystem.IsMacOS() ? OnMac(bitmap)
            : (from rows in use(IO.lift(() => bitmap.LockBits(new System.Drawing.Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.ReadOnly,
                    PixelFormat.Format32bppPArgb)), rows => IO.lift(() => bitmap.UnlockBits(rows)))
               let info = new SKImageInfo(bitmap.Width, bitmap.Height, SKColorType.Bgra8888, SKAlphaType.Premul)
               from image in IO.lift(() => Optional(SKImage.FromPixelCopy(info, rows.Scan0, rows.Stride)).ToFin(Fault.Of(RhinoReason.Missing, bitmap.Size)))
               select image).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<SKImage> OnMac(System.Drawing.Bitmap bitmap)
        => IO.lift(() => Optional(Runtime.GetINativeObject<CGImage>(bitmap.GetHbitmap(), owns: false)).ToFin(Fault.Of(RhinoReason.Missing, bitmap.Size)).Bind(static image => {
            using SKBitmap pixels = new(new SKImageInfo((int)image.Width, (int)image.Height, SKColorType.Bgra8888, SKAlphaType.Premul));
            using CGColorSpace? space = CGColorSpace.CreateSrgb();
            using (CGBitmapContext context = new(pixels.GetPixels(), pixels.Width, pixels.Height, 8, pixels.RowBytes, space, CGBitmapFlags.PremultipliedFirst | CGBitmapFlags.ByteOrder32Little)) {
                context.SetBlendMode(CGBlendMode.Copy);
                context.DrawImage(new CGRect(0, 0, pixels.Width, pixels.Height), image);
            }

            pixels.SetImmutable();
            return Optional(SKImage.FromBitmap(pixels)).ToFin(Fault.Of(RhinoReason.Missing, pixels.Info));
        }));
}
