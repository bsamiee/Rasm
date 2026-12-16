using CoreAnimation;
using Eto.Forms;
using Rasm.UI.Editing;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Hosting;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AppKitBackdropTests {

    // --- [MATERIAL]

    [Fact]
    public Task ReplacingGlassWithSolidKeepsThePaneAndRemovesTheNativeGlass()
        => Application.Instance.InvokeAsync(static () => {
            using NSWindow window = new(new CGRect(0, 0, 320, 240), NSWindowStyle.Borderless, NSBackingStore.Buffered, deferCreation: true);
            using AppKitPaneHost host = new(TimeProvider.System);
            Key pane = new Key.Ordinal(1u);
            host.Cover(Some(window), HashMap<Key, NSView>((new Key.Ordinal(2u), Assert.IsType<NSView>(window.ContentView, exactMatch: false)))).Run();
            SKRect frame = SKRect.Create(20f, 24f, 100f, 60f);
            BackdropShape shape = new(new Backdrop.Glass(GlassStyle.Clear), SKRect.Create(frame.Size),
                Corners.Validated(13f, 13f, 13f, 13f).ThrowIfFail(), CornerCurve.Continuous, host.Appearance.Run().Palette.Ground);
            host.Apply([
                new PaneChange.Opened(pane, PanePlane.Above),
                new PaneChange.Moved(pane, None, frame, frame, 1f),
                new PaneChange.Backed(pane, [shape]),
            ]).Run();
            NSView seat = Assert.IsType<NSView>(TestHost.Overlay(window).ContentView, exactMatch: false);
            NSGlassEffectView glass = Assert.IsType<NSGlassEffectView>(Assert.Single(seat.Subviews));
            NSView content = Assert.IsType<NSView>(glass.ContentView, exactMatch: false);
            host.Apply([new PaneChange.Backed(pane, [shape with { Backdrop = new Backdrop.Solid() }])]).Run();

            Assert.Same(content, Assert.Single(seat.Subviews));
        });

    // --- [CORNERS]

    [Theory]
    [InlineData(64, 64, 0f)]
    [InlineData(200, 60, 12f)]
    [InlineData(64, 64, 20f)]
    public Task ContinuousCornerCoverageMatchesCoreAnimationAtThePixelBoundary(int width, int height, float radius)
        => Application.Instance.InvokeAsync(() => {
            byte[] native = Layered(width, height, radius);
            byte[] drawn = Traced(width, height, radius);
            Assert.All(Enumerable.Range(0, width * height),
                pixel => Assert.InRange(Math.Abs(native[pixel * 4 + 3] - drawn[pixel * 4 + 3]), 0, byte.MaxValue / 2));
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
