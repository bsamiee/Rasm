using System.Drawing;
using Rasm.RhinoCommon.Display.Viewport;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Display.Viewport;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PictureTilesTests {
    [Fact]
    public void APictureThatFitsIsOneTileHoweverWideTheBorder() {
        Rectangle picture = new(0, 0, 40, 30);
        Assert.Equal([new PictureTile(picture, picture)], new PictureTiles(picture.Size) { Border = 64 }.Of(picture.Size).ThrowIfFail());
    }
}
