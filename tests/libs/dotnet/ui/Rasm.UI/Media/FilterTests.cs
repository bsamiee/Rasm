using Rasm.Testing;
using Rasm.UI.Media;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FilterTests {

    [Fact]
    public void CssValidatesAmountsAndProducesExactPixelResults() {
        Expect.FailedReason(Filter.Css.Validated(FilterFunction.Blur, -1f), UIReason.Range);
        Expect.FailedReason(Filter.Css.Validated(FilterFunction.Grayscale, float.NaN), UIReason.Range);
        Expect.FailedReason(Filter.Css.Validated(FilterFunction.HueRotate, float.PositiveInfinity), UIReason.Range);
        Assert.True(Filter.Css.Validated(FilterFunction.HueRotate, -90f).IsSucc);

        static SKColor ApplyFilter(Filter filter, SKColor source) {
            using SKColorSpace srgb = SKColorSpace.CreateSrgb();
            PaintTarget target = new(SKRect.Create(4f, 4f), static _ => None, static _ => 0f, static _ => None);
            using SKImageFilter imageFilter = Filter.Chained([filter], target, SKRect.Create(4f, 4f)).IfNone(static () => throw new InvalidOperationException());
            using SKSurface surface = SKSurface.Create(new SKImageInfo(4, 4, SKColorType.Rgba8888, SKAlphaType.Premul, srgb));
            using SKPaint paint = new() { Color = source, ImageFilter = imageFilter };
            surface.Canvas.Clear(SKColors.Transparent);
            surface.Canvas.DrawRect(SKRect.Create(4f, 4f), paint);
            using SKPixmap pixmap = surface.PeekPixels();
            return pixmap.GetPixelColor(2, 2);
        }

        SKColor inverted = ApplyFilter(Filter.Css.Validated(FilterFunction.Invert, 1f).ThrowIfFail(), new SKColor(51, 102, 204, 255));
        Assert.InRange(Math.Abs(inverted.Red - 204), 0, 2);
        Assert.InRange(Math.Abs(inverted.Green - 153), 0, 2);
        Assert.InRange(Math.Abs(inverted.Blue - 51), 0, 2);

        SKColor darkened = ApplyFilter(Filter.Css.Validated(FilterFunction.Brightness, 0f).ThrowIfFail(), new SKColor(200, 150, 100, 255));
        Assert.Equal(0, darkened.Red);
        Assert.Equal(0, darkened.Green);
        Assert.Equal(0, darkened.Blue);

        SKColor gray = ApplyFilter(Filter.Css.Validated(FilterFunction.Grayscale, 1f).ThrowIfFail(), new SKColor(255, 0, 0, 255));
        Assert.InRange(Math.Abs(gray.Red - 54), 0, 2);
        Assert.InRange(Math.Abs(gray.Green - 54), 0, 2);
        Assert.InRange(Math.Abs(gray.Blue - 54), 0, 2);

        SKColor rotated = ApplyFilter(Filter.Css.Validated(FilterFunction.HueRotate, 360f).ThrowIfFail(), new SKColor(180, 70, 40, 255));
        Assert.InRange(Math.Abs(rotated.Red - 180), 0, 2);
        Assert.InRange(Math.Abs(rotated.Green - 70), 0, 2);
        Assert.InRange(Math.Abs(rotated.Blue - 40), 0, 2);
    }
}
