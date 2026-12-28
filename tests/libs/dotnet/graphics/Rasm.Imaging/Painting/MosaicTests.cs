using Rasm.Imaging.Painting;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Painting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MosaicTests {
    [Fact]
    public void AGlyphIsAWholeGraphemeInACellOfWholePixels() {
        Tiling.Glyphs glyphs = Tiling.Glyphs.Validated("A👩‍🔬e\u0301", 16.01d).ThrowIfFail();

        Assert.Equal(["A", "👩‍🔬", "e\u0301"], glyphs.Elements);
        Assert.Equal((34, 34), (glyphs.Extent.Width, glyphs.Extent.Height));
    }

    [Theory]
    [InlineData("", 16d)]
    [InlineData("👩‍🔬A👩‍🔬", 16d)]
    [InlineData("A\nB", 16d)]
    [InlineData("AB", 0d)]
    public void GlyphsRefuseAnEmptyRepeatedOrUnprintableCharacterAndACellOfNoSize(string characters, double cell)
        => Expect.FailedReason(Tiling.Glyphs.Validated(characters, cell), ImagingReason.Range);
}
