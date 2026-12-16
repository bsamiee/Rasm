using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MarksTests {

    // --- [PLOT_CACHES]

    [Fact]
    public void MarkSeparatesTheRampsOfIdenticalFiguresInThePaintCache() {
        using Shaping shaping = new();
        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        SKImageInfo info = new(64, 64, SKColorType.Rgba8888, SKAlphaType.Premul, srgb);
        using SKSurface surface = SKSurface.Create(info);
        using PaintCache cache = new(new PaintDevice.Raster(), info, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(info.Size));
        PaintContext context = new(SKMatrix.Identity);
        float[] values = [0f, 1f];
        Figure.Field field = Figure.Field.Validated(2, 1, new Samples(values)).ThrowIfFail();
        Figure.Points points = new([new Vector2(0.25f, 0.5f), new Vector2(0.75f, 0.5f)]) { Values = field.Values };

        Assert.Equal((SKColors.Red, SKColors.Red), Render(SKColors.Red));
        Assert.Equal((SKColors.Blue, SKColors.Blue), Render(SKColors.Blue));

        (SKColor Field, SKColor Point) Render(SKColor rampColor) {
            StyleSheet sheet = new(HashMap((StyleRole.Series, new ViewStyle {
                Scale = new ColorRamp.Stepped([new Stop(new ColorValue.Fixed(((SKColorF)rampColor).ToUnicolour()), Fraction.MinValue)]),
                Strokes = Seq(new Stroke(new ColorValue.Ink(Ink.Strong))),
                Lengths = [(StyleLength.Stroke, new Metric.Points(12f))],
            })));
            return (Pixel(field), Pixel(points));

            SKColor Pixel(Figure figure) {
                LayoutNode laid = Laid(shaping, info.Size, new View.Mark(figure) { Style = new(StyleRole.Series) { Rules = sheet } });
                surface.Canvas.Clear(SKColors.Transparent);
                Marks.Mark(surface.Canvas, new PaintPass(cache, new Painting(laid, shaping, NodaTime.Duration.Zero)), laid, context, figure, frame);
                using SKPixmap pixels = surface.PeekPixels();
                return pixels.GetPixelColor(16, 32);
            }
        }
    }

    // --- [LABELS]

    [Fact]
    public void LabelPositionsSharedTypesettingAtEachOffset() {
        using Shaping shaping = new();
        SKImageInfo info = new(128, 64, SKColorType.Rgba8888, SKAlphaType.Premul);
        using SKSurface surface = SKSurface.Create(info);
        using PaintCache cache = new(new PaintDevice.Raster(), info, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        Figure.Label label = new(new Figure.Path([new Vector2(0f, 0.5f), new Vector2(1f, 0.5f)]), ["Ink"]);
        LayoutNode.Text layout = Assert.IsType<LayoutNode.Text>(Laid(shaping, info.Size, new View.Mark(label) { Style = new(StyleRole.Label) }));
        PaintContext context = new(SKMatrix.Identity) { Plot = PlotPlane.Cartesian.Unit.In(SKRect.Create(info.Size)) };
        PaintPass pass = new(cache, new Painting(layout, shaping, NodaTime.Duration.Zero));
        const float Advance = 40f;

        Marks.Label(surface.Canvas, pass, layout, context, label, SKColors.Black);
        Marks.Label(surface.Canvas, pass, layout, context, label with { Offset = Advance }, SKColors.Black);
        Marks.Label(surface.Canvas, pass, layout, context, label with { Offset = info.Width + Advance }, SKColors.Black);

        float[] left = [.. cache.Labels.Values.Somes().Map(static blob => blob.Bounds.Left).Order()];
        Assert.Equal(2, left.Length);
        Assert.Equal(Advance, left[1] - left[0], tolerance: 0.25f);
    }

    private static LayoutNode Laid(Shaping shaping, SKSize size, View view) {
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        return Layouts.Arrange(new LayoutPass([], [], shaping, theme.Host.Format, Tier.Panel, size.Width), Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel),
            new Key.Named("pane"), view, size);
    }
}
