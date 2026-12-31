using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Media;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using SkiaSharp;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Skia.Tests.Controls.Images;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ImageComparisonTests(RasterFixture raster) {
    private static readonly SKRect s_frame = SKRect.Create(80f, 40f);

    [Fact]
    public void ALoupeOverTheFirstSideOfAWipeMagnifiesTheFirstPicture() {
        using ImageSource.Still before = Pictured(SKColors.Red);
        using ImageSource.Still after = Pictured(SKColors.Lime);
        Bound<Fraction> edge = new(new Key.Named("split"), "Split", Some(Fraction.Half), static _ => unitIO) { Settable = true };

        Assert.Equal(SKColors.Red, Drawn(new ImageView(after) {
            Compared = new ImageComparison(before) { Shown = new ComparisonMode.Wipe(edge) },
            Loupe = new Loupe(new UnitRect(UnitPoint.Start, UnitPoint.Clamped(new Vector2(0.25f, 1f)))),
        }));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void TheScaleOfADifferenceReadsHowFarThePicturesPartAndNotTheirColors(bool apart) {
        using ImageSource.Still first = Pictured(SKColors.White);
        using ImageSource.Still second = Pictured(apart ? SKColors.Black : SKColors.White);
        SKColor shown = Drawn(new ImageComparison(first, second) {
            Shown = new ComparisonMode.Difference {
                Scale = new ColorRamp.Smooth([new RampStop(new Unicolour("#0000FF"), Fraction.MinValue), new RampStop(new Unicolour("#FF0000"), Fraction.MaxValue)]),
            },
        });

        Assert.InRange(apart ? shown.Red : shown.Blue, 250, 255);
        Assert.InRange(apart ? shown.Blue : shown.Red, 0, 5);
    }

    private ImageSource.Still Pictured(SKColor color) => new(Snapshots.Draw(raster.Format.WithSize(SKRectI.Round(s_frame).Size), canvas => canvas.Clear(color)));

    private SKColor Drawn(View view) {
        using SKImage image = raster.Still(view.Grown(), s_frame).Image(raster.Format, 1f).Run();
        using SKPixmap pixels = image.PeekPixels();
        return pixels.GetPixelColor(10, 20);
    }
}
