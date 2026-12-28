using System.Globalization;
using CoreAnimation;
using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Testing;
using SkiaSharp;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Skia.AppKit.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AppKitBackdropTests {
    [Fact]
    public Task ReplacingGlassWithSolidKeepsThePaneAndRemovesTheNativeGlassBeneathIt()
        => TestHost.RunAsync(static () => {
            using TestHost.Window window = new(new CGRect(0, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            host.Cover([window.Covered(2u)]).Run();
            SKRect frame = SKRect.Create(20f, 24f, 100f, 60f);
            BackdropShape shape = new(new Backdrop.Glass(GlassStyle.Clear), SKRect.Create(frame.Size),
                Corners.Round(13f).ThrowIfFail(), CornerCurve.Continuous, host.Appearance.Run().ColorScheme.Ground) { Opacity = 0.25f };
            PresentedPane pane = host.Pane(new Key.Ordinal(1u), PanePlane.Above, frame) with { Opacity = 0.5f, Backdrops = [shape] };
            host.Present(pane);
            (NSGlassEffectView glass, NSView content) = window.Panes switch {
                [NSGlassEffectView beneath, var drawn] => (beneath, drawn),
                var other => throw FailException.ForFailure(string.Create(CultureInfo.InvariantCulture, $"expected the glass beneath its pane, got {other.Length} views")),
            };
            Assert.Equal((0.125d, 0.5d), ((double)glass.AlphaValue, (double)content.AlphaValue));

            host.Present(pane with { Backdrops = [shape with { Corners = Corners.Round(8f).ThrowIfFail() }] });
            Assert.Equal([glass, content], window.Panes);
            Assert.Equal(8d, (double)glass.CornerRadius);
            host.Present(pane with { Backdrops = [shape with { Backdrop = new Backdrop.Solid() }] });

            Assert.Same(content, Assert.Single(window.Panes));
        });

    [Theory]
    [InlineData(64, 64, 0f)]
    [InlineData(200, 60, 12f)]
    [InlineData(64, 64, 20f)]
    public Task ATracedContinuousCornerMatchesCoreAnimationsCoverage(int width, int height, float radius)
        => TestHost.RunAsync(() => {
            using SKBitmap pixels = new(new SKImageInfo(width, height, SKColorType.Rgba8888, SKAlphaType.Premul));
            using SKCanvas canvas = new(pixels);
            using SKRoundRect shape = new(SKRect.Create(width, height), radius);
            using SKPath outline = CornerCurve.Continuous.Traced(shape);
            using SKPaint fill = new() { IsAntialias = true, Color = SKColors.White };
            canvas.Clear(SKColors.Transparent);
            canvas.DrawPath(outline, fill);

            byte[] continuous = Layered(width, height, radius, CACornerCurve.Continuous);
            byte[] drawn = pixels.GetPixelSpan().ToArray();
            double Covered(byte[] held) => Enumerable.Range(0, width * height).Sum(pixel => held[pixel * 4 + 3]) / (double)byte.MaxValue;
            double separation = Math.Abs(Covered(continuous) - Covered(Layered(width, height, radius, CACornerCurve.Circular)));
            Assert.Equal(radius > 0f, separation > 0d);
            Assert.All(Enumerable.Range(0, width * height),
                pixel => Assert.InRange(Math.Abs(continuous[pixel * 4 + 3] - drawn[pixel * 4 + 3]), 0, byte.MaxValue / 2));
            Expect.Close(Covered(continuous), Covered(drawn), separation / 2d, static (expected, actual) => Math.Abs(expected - actual));
        });

    private static byte[] Layered(int width, int height, float radius, CACornerCurve curve) {
        byte[] pixels = new byte[width * height * 4];
        using CGColorSpace? space = CGColorSpace.CreateSrgb();
        using CGBitmapContext context = new(pixels, width, height, 8, (nint)width * 4, space, CGImageAlphaInfo.PremultipliedLast);
        using CGColor white = new(1, 1, 1, 1);
        using CALayer layer = new() { Frame = new CGRect(0, 0, width, height), BackgroundColor = white, CornerRadius = radius, CornerCurve = curve };
        layer.RenderInContext(context);
        return pixels;
    }
}
