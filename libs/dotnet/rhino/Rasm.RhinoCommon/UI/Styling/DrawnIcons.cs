using System.Drawing.Imaging;
using System.Runtime.Versioning;
using System.Text;
using CoreGraphics;
using ObjCRuntime;
using Rasm.RhinoCommon.Documents;
using Rhino.Resources;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DrawnIcons {
    extension(IconResource icon) {
        public Fin<Skia.Media.Icon> Drawn
            => icon switch {
                IconResource.Embedded { Assembly: var assembly, Stem: var stem } => Skia.Media.Icon.Embedded(assembly, stem),
                IconResource.Inline art => new Skia.Media.Icon.Art(art.Id.ToString("D"), Encoded(art.Svg)) { Dark = art.Dark.Map(Encoded) },
                IconResource.Host { Id: var id } => Optional(ImageResources.SvgFromResourceId(id, darkMode: false)).ToFin(Fault.Of(RhinoReason.Missing, icon))
                    .Map<Skia.Media.Icon>(light => new Skia.Media.Icon.Art(id.ToString("D"), Encoded(light)) {
                        Dark = Optional(ImageResources.SvgFromResourceId(id, darkMode: true)).Filter(svg => !string.Equals(light, svg, StringComparison.Ordinal)).Map(Encoded),
                    }),
            };
    }

    private static SKData Encoded(string svg) => SKData.CreateCopy(Encoding.UTF8.GetBytes(svg));

    public static IO<SKImage> Pixels(System.Drawing.Bitmap bitmap)
        => OperatingSystem.IsMacOS() ? PixelsOnMac(bitmap)
            : (from rows in use(IO.lift(() => bitmap.LockBits(new System.Drawing.Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.ReadOnly,
                    System.Drawing.Imaging.PixelFormat.Format32bppPArgb)), rows => IO.lift(() => bitmap.UnlockBits(rows)))
               let info = new SKImageInfo(bitmap.Width, bitmap.Height, SKColorType.Bgra8888, SKAlphaType.Premul)
               from image in IO.lift(() => Optional(SKImage.FromPixelCopy(info, rows.Scan0, rows.Stride)).ToFin(Fault.Of(RhinoReason.Missing, bitmap.Size)))
               select image).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<SKImage> PixelsOnMac(System.Drawing.Bitmap bitmap)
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
