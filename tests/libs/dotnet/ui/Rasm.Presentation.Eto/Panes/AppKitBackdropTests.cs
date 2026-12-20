using CoreAnimation;
using Eto.Forms;
using Rasm.Testing;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Eto.Panes;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Media;
using Rasm.Presentation.Styling;
using SkiaSharp;
using Xunit;

namespace Rasm.Presentation.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AppKitBackdropTests {

    // --- [MATERIAL]

    [Fact]
    public Task ReplacingGlassWithSolidKeepsThePaneAndRemovesTheNativeGlass()
        => Application.Instance.InvokeAsync(static () => {
            using TestHost.Window window = new(new CGRect(0, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key pane = new Key.Ordinal(1u);
            host.Cover(Some<NSWindow>(window), HashMap<Key, NSView>((new Key.Ordinal(2u), Assert.IsType<NSView>(window.ContentView, exactMatch: false)))).Run();
            SKRect frame = SKRect.Create(20f, 24f, 100f, 60f);
            BackdropShape shape = new(new Backdrop.Glass(GlassStyle.Clear), SKRect.Create(frame.Size),
                Corners.Round(13f).ThrowIfFail(), CornerCurve.Continuous, host.Appearance.Run().Palette.Ground);
            host.Apply([
                new PaneChange.Opened(pane, PanePlane.Above),
                new PaneChange.Moved(pane, None, frame, frame, 1f),
                new PaneChange.Backed(pane, [shape]),
            ]).Run();
            NSView seat = Assert.IsType<NSView>(TestHost.Overlay(window).ContentView, exactMatch: false);
            NSGlassEffectView glass = Assert.IsType<NSGlassEffectView>(Assert.Single(seat.Subviews));
            NSView content = Assert.IsType<NSView>(glass.ContentView, exactMatch: false);
            host.Apply([new PaneChange.Backed(pane, [shape with { Corners = Corners.Round(8f).ThrowIfFail() }])]).Run();
            Assert.Same(glass, Assert.Single(seat.Subviews));
            Assert.Equal(8d, (double)glass.CornerRadius);
            host.Apply([new PaneChange.Backed(pane, [shape with { Backdrop = new Backdrop.Solid() }])]).Run();

            Assert.Same(content, Assert.Single(seat.Subviews));
        });

    // --- [CORNERS]

    [Theory]
    [InlineData(64, 64, 0f)]
    [InlineData(200, 60, 12f)]
    [InlineData(64, 64, 20f)]
    public Task ATracedContinuousCornerMatchesCoreAnimationsCoverage(int width, int height, float radius)
        => Application.Instance.InvokeAsync(() => {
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
