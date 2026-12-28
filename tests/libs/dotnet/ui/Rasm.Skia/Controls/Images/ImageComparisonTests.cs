using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using SkiaSharp;
using Wacton.Unicolour;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Images;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ImageComparisonTests(RasterFixture raster) {
    private static readonly SKRect s_frame = SKRect.Create(80f, 40f);

    private static Bound<Fraction> Edge(string name, float at) => new(new Key.Named(name), name, Some(Fraction.Create(at)), static _ => unitIO) { Settable = true };

    private ImageSource.Still Pictured(SKColor left, SKColor right)
        => new(Snapshots.Draw(raster.Format.WithSize(SKRectI.Round(s_frame).Size), canvas => {
            canvas.Clear(left);
            using SKPaint paint = new() { Color = right };
            canvas.DrawRect(SKRect.Create(s_frame.MidX, 0f, s_frame.MidX, s_frame.Height), paint);
        }));

    private Seq<SKColor> Colors(View view, params Seq<SKPointI> at) {
        using SKImage image = raster.Composed(view, s_frame).Image(raster.Format, 1f).Run();
        using SKPixmap pixels = image.PeekPixels();
        return at.Map(point => pixels.GetPixelColor(point.X, point.Y)).Strict();
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AWipeShowsEachPictureOnItsOwnSideOfTheDividerOnItsOwnAndInAnImageView(bool inspected) {
        using ImageSource.Still before = Pictured(SKColors.Red, SKColors.Red);
        using ImageSource.Still after = Pictured(SKColors.Lime, SKColors.Lime);
        ComparisonMode wipe = new ComparisonMode.Wipe(Edge("split", 0.25f));
        View view = inspected
            ? new ImageView(after) { Compared = new ImageComparison(before) { Shown = wipe } }
            : new ImageComparison(before, after) { Shown = wipe };

        Assert.Equal<SKColor>([SKColors.Red, SKColors.Lime], Colors(view.Grown(), new SKPointI(8, 4), new SKPointI(40, 4)));
    }

    [Fact]
    public void AWipeWithABlendMixesTheFirstPictureIntoTheSecondOnItsOwnSideAlone() {
        using ImageSource.Still before = Pictured(SKColors.Yellow, SKColors.Yellow);
        using ImageSource.Still after = Pictured(SKColors.Cyan, SKColors.Cyan);
        ImageComparison wiped = new(before, after) {
            Shown = new ComparisonMode.Wipe(Edge("split", 0.5f)) { Blend = SKBlender.CreateBlendMode(SKBlendMode.Multiply) },
        };

        Assert.Equal<SKColor>([SKColors.Lime, SKColors.Cyan], Colors(wiped.Grown(), new SKPointI(10, 4), new SKPointI(70, 4)));
    }

    [Fact]
    public void ALoupeOverTheFirstSideOfAWipeMagnifiesTheFirstPicture() {
        using ImageSource.Still before = Pictured(SKColors.Red, SKColors.Red);
        using ImageSource.Still after = Pictured(SKColors.Lime, SKColors.Lime);
        ImageView view = new(after) {
            Compared = new ImageComparison(before) { Shown = new ComparisonMode.Wipe(Edge("split", 0.5f)) },
            Loupe = new Loupe(new UnitRect(UnitPoint.Start, UnitPoint.Clamped(new Vector2(0.25f, 1f)))),
        };

        Assert.Equal<SKColor>([SKColors.Red], Colors(view.Grown(), new SKPointI(10, 20)));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void TheScaleOfADifferenceReadsHowFarThePicturesPartAndNotTheirColors(bool apart) {
        using ImageSource.Still first = Pictured(SKColors.White, SKColors.White);
        using ImageSource.Still second = apart ? Pictured(SKColors.Black, SKColors.Black) : Pictured(SKColors.White, SKColors.White);
        SKColor shown = Colors(new ImageComparison(first, second) {
            Shown = new ComparisonMode.Difference {
                Scale = new ColorRamp.Smooth([new RampStop(new Unicolour("#0000FF"), Fraction.MinValue), new RampStop(new Unicolour("#FF0000"), Fraction.MaxValue)]),
            },
        }.Grown(), new SKPointI(20, 10))[0];

        Assert.InRange(apart ? shown.Red : shown.Blue, 250, 255);
        Assert.InRange(apart ? shown.Blue : shown.Red, 0, 5);
    }

    [Fact]
    public void EachSliceShowsThePartOfItsPictureThatLiesUnderIt() {
        using ImageSource.Still first = Pictured(SKColors.Red, SKColors.Blue);
        using ImageSource.Still second = Pictured(SKColors.White, SKColors.Lime);
        ImageComparison slices = new(first, second) { Shown = new ComparisonMode.Slices(), Spacing = new StyleLength(0f) };

        Assert.Equal<SKColor>([SKColors.Red, SKColors.Red, SKColors.Lime, SKColors.Lime],
            Colors(slices.Grown(), new SKPointI(4, 10), new SKPointI(36, 10), new SKPointI(44, 10), new SKPointI(76, 10)));
    }

    [Fact]
    public void ADividerBetweenThreePicturesStopsAtItsNeighbour() {
        using ImageSource.Still picture = Pictured(SKColors.Red, SKColors.Lime);
        ImageComparison wiped = new(picture, picture, picture) { Shown = new ComparisonMode.Wipe(Edge("first", 0.25f), Edge("second", 0.5f)) };
        Seq<Interaction.Drag<Fraction>> dividers = toSeq(Flattened(wiped, raster.Context).Choose(static view => view.Behavior.Interaction).OfType<Interaction.Drag<Fraction>>()).Strict();

        Fraction Dragged(int divider, float to) => dividers[divider].Grips.Moved(Fraction.MinValue, [new Grip(new Key.Ordinal(0u), new Vector2(to, 0f))], KeyModifiers.None).Value;
        Assert.Equal(Fraction.Create(0.5f), Dragged(0, 0.9f));
        Assert.Equal(Fraction.Create(0.25f), Dragged(1, 0.1f));
        Assert.Equal(Fraction.Create(0.75f), Dragged(1, 0.75f));
    }
}
