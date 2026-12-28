#if !WINDOWS
using System.Drawing;
using System.Runtime.Versioning;
using CsCheck;
using Rasm.RhinoCommon.Capture;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Capture;

// --- [TESTS] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class ViewportCaptureTests {
    [Fact]
    public void TilesCoverEveryPixelOnceAndDrawTheirMarginWhereThePictureHasOne()
        => Gen.Int[1, 400].Select(Gen.Int[1, 400], Gen.Int[30, 150], Gen.Int[30, 150], Gen.Int[0, 40]).Sample(static (width, height, across, down, margin) => {
            Size whole = new(width, height);
            Rectangle picture = new(Point.Empty, whole);
            Seq<(Rectangle Area, Rectangle Drawn)> tiles = ViewportCapture.Tiles(whole, new Size(across, down), margin).ThrowIfFail();
            Assert.Equal(width * height, tiles.Sum(static tile => tile.Area.Width * tile.Area.Height));
            Assert.All(tiles, (tile, index) => {
                Assert.True(tile.Area.Width <= across && tile.Area.Height <= down && picture.Contains(tile.Area));
                Assert.DoesNotContain(tiles.Take(index), prior => prior.Area.IntersectsWith(tile.Area));
                Assert.Equal((int.Max(0, tile.Area.Left - margin), int.Min(width, tile.Area.Right + margin)), (tile.Drawn.Left, tile.Drawn.Right));
                Assert.Equal((int.Max(0, tile.Area.Top - margin), int.Min(height, tile.Area.Bottom + margin)), (tile.Drawn.Top, tile.Drawn.Bottom));
            });
        });
}

#endif
