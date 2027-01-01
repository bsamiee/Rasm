using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Media;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Skia.Tests.Controls.Images;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ImageComparisonTests(RasterFixture raster) {
    private static readonly SKRect s_frame = SKRect.Create(80f, 40f);

    [Fact]
    public void ALoupeOverTheFirstSideOfAWipeMagnifiesTheFirstPicture() {
        using ImageSource.Still before = raster.Solid(s_frame, SKColors.Red);
        using ImageSource.Still after = raster.Solid(s_frame, SKColors.Lime);
        Bound<Fraction> edge = new(new Key.Named("split"), "Split", Some(Fraction.Half), static _ => unitIO) { Settable = true };

        ImageView view = new(after) {
            Compared = new ImageComparison(before) { Shown = new ComparisonMode.Wipe(edge) },
            Loupe = new Loupe(new UnitRect(UnitPoint.Start, UnitPoint.Clamped(new Vector2(0.25f, 1f)))),
        };

        Assert.Equal(SKColors.Red, raster.Read(view.Grown(), s_frame, static pixels => pixels.GetPixelColor(10, 20)));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void TheScaleOfADifferenceReadsHowFarThePicturesPartAndNotTheirColors(bool apart) {
        using ImageSource.Still first = raster.Solid(s_frame, SKColors.White);
        using ImageSource.Still second = raster.Solid(s_frame, apart ? SKColors.Black : SKColors.White);
        ImageComparison view = new(first, second) {
            Shown = new ComparisonMode.Difference {
                Scale = new ColorRamp.Smooth([new RampStop(new Unicolour("#0000FF"), Fraction.MinValue), new RampStop(new Unicolour("#FF0000"), Fraction.MaxValue)]),
            },
        };
        SKColor shown = raster.Read(view.Grown(), s_frame, static pixels => pixels.GetPixelColor(10, 20));

        Assert.InRange(apart ? shown.Red : shown.Blue, 250, 255);
        Assert.InRange(apart ? shown.Blue : shown.Red, 0, 5);
    }
}
