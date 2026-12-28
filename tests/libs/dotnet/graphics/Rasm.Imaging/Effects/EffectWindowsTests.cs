using System.Drawing;
using CsCheck;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Xunit;

namespace Rasm.Imaging.Tests.Effects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EffectWindowsTests {
    private static readonly PixelExtent s_largest = PixelExtent.Validated(16_384, 16_384).ThrowIfFail();

    [Fact]
    public void WindowsCoverAPartOnceReachAsFarAsTheEffectsReadAndStartOnTheirGrid()
        => (from pixels in Gen.Int[0, 5_500]
            from grid in Gen.Int[0, 6]
            from width in Gen.Int[1, 40_000]
            from height in Gen.Int[1, 40_000]
            from top in Gen.Int[0, height - 1]
            from rows in Gen.Int[1, height - top]
            select (Reach: new EffectReach(pixels, 1 << grid), Extent: PixelExtent.Validated(width, height).ThrowIfFail(), Part: new Rectangle(0, top, width, rows))).Sample(static drawing => {
                EffectWindows windows = EffectWindows.Of(drawing.Extent, drawing.Reach, s_largest).ThrowIfFail();
                Seq<Rectangle> cells = windows.Cells(drawing.Part);

                Assert.Equal((long)drawing.Part.Width * drawing.Part.Height, cells.Sum(static cell => (long)cell.Width * cell.Height));
                Assert.Equal(drawing.Part, cells.Tail.Fold(cells[0], Rectangle.Union));
                Assert.All(cells, cell => {
                    Rectangle window = windows.Around(cell);
                    Assert.True(window.Width <= s_largest.Width && window.Height <= s_largest.Height);
                    Assert.Equal((0, 0), (window.X % drawing.Reach.Grid, window.Y % drawing.Reach.Grid));
                    Assert.True(window.X is 0 || cell.X - window.X >= drawing.Reach.Pixels);
                    Assert.True(window.Bottom == drawing.Extent.Height || (window.Bottom - cell.Bottom >= drawing.Reach.Pixels && window.Bottom % drawing.Reach.Grid is 0));
                });
            }, iter: 400);
}
