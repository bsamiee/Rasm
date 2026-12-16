using CoreAnimation;
using Eto.Forms;
using Rasm.UI.Styling;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AppKitBackdropTests {

    // --- [CORNERS]

    [Theory]
    [InlineData(120, 80, 8f)]
    [InlineData(120, 80, 16f)]
    [InlineData(200, 60, 12f)]
    [InlineData(64, 64, 20f)]
    [InlineData(300, 300, 48f)]
    public Task ContinuousCornersCoverWhatCoreAnimationCovers(int width, int height, float radius)
        => Application.Instance.InvokeAsync(() => {
            byte[] native = Layered(width, height, radius);
            byte[] drawn = Traced(width, height, radius);
            Assert.All(Enumerable.Range(0, width * height), pixel => Assert.InRange(Math.Abs(native[pixel * 4 + 3] - drawn[pixel * 4 + 3]), 0, 127));
        });

    private static byte[] Layered(int width, int height, float radius) {
        byte[] pixels = new byte[width * height * 4];
        using CGColorSpace? space = CGColorSpace.CreateSrgb();
        using CGBitmapContext context = new(pixels, width, height, 8, width * 4, space, CGImageAlphaInfo.PremultipliedLast);
        using CGColor white = new(1, 1, 1, 1);
        using CALayer layer = new() { Frame = new CGRect(0, 0, width, height), BackgroundColor = white, CornerRadius = radius, CornerCurve = CACornerCurve.Continuous };
        layer.RenderInContext(context);
        return pixels;
    }

    private static byte[] Traced(int width, int height, float radius) {
        using SKBitmap pixels = new(new SKImageInfo(width, height, SKColorType.Rgba8888, SKAlphaType.Premul));
        using SKCanvas canvas = new(pixels);
        using SKRoundRect shape = new(SKRect.Create(width, height), radius);
        using SKPath outline = CornerCurve.Continuous.Traced(shape);
        using SKPaint fill = new() { IsAntialias = true, Color = SKColors.White };
        canvas.Clear(SKColors.Transparent);
        canvas.DrawPath(outline, fill);
        return pixels.GetPixelSpan().ToArray();
    }
}
