using System.Runtime.Versioning;
using CoreGraphics;
using Foundation;
using Metal;
using Rasm.Skia;
using SkiaSharp;

namespace Rasm.Eto.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal static class AppKitPixels {
    private static readonly SKColorSpace s_displayP3 = SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Srgb, SKColorSpaceXyz.DisplayP3);
    private static readonly SKColorSpace s_linearP3 = SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Linear, SKColorSpaceXyz.DisplayP3);

    internal static (MTLPixelFormat Pixels, NSString Space, SKImageInfo Image) Format(bool extended, SKSizeI size = default)
        => extended switch {
            false => (MTLPixelFormat.BGRA8Unorm, CGColorSpaceNames.DisplayP3, new SKImageInfo(size.Width, size.Height, SKColorType.Bgra8888, SKAlphaType.Premul, s_displayP3)),
            true => (MTLPixelFormat.RGBA16Float, CGColorSpaceNames.ExtendedLinearDisplayP3, new SKImageInfo(size.Width, size.Height, SKColorType.RgbaF16, SKAlphaType.Premul, s_linearP3)),
        };

    internal static Fin<T> Read<T>(SKSurface surface, bool extended, Func<CGImage, T> publish) {
        using SKPixmap? pixels = surface.PeekPixels();
        using CGColorSpace? colors = CGColorSpace.CreateWithName(Format(extended).Space);
        return (pixels, colors) switch {
            ( { } data, { } gamut) => Try.lift(() => Published(data, gamut)).Run(),
            _ => Fault.Of(SkiaReason.Refused, surface.Canvas.DeviceClipBounds),
        };

        T Published(SKPixmap data, CGColorSpace gamut) {
            (int component, int pixel, CGBitmapFlags flags) = extended switch {
                false => (8, 32, CGBitmapFlags.PremultipliedFirst | CGBitmapFlags.ByteOrder32Little),
                true => (16, 64, CGBitmapFlags.PremultipliedLast | CGBitmapFlags.FloatComponents | CGBitmapFlags.ByteOrder16Little),
            };
            using NSData bytes = NSData.FromBytes(data.GetPixels(), (nuint)data.BytesSize64);
            using CGDataProvider provider = new(bytes);
            using CGImage image = new(data.Width, data.Height, component, pixel, data.RowBytes,
                gamut, flags, provider, decode: null, shouldInterpolate: false, CGColorRenderingIntent.Default);
            return publish(image);
        }
    }
}
