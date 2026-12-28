using Rasm.Imaging.Painting;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Painting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GlyphCellsTests {
    [Theory]
    [InlineData(0.25d, 1)]
    [InlineData(16.01d, 17)]
    [InlineData(11_585d, 11_585)]
    public void GlyphsPreserveEachGraphemeAndDeriveTheirAtlas(double cell, int side) {
        Tiling.Glyphs glyphs = Tiling.Glyphs.Validated("A👩‍🔬e\u0301", cell).ThrowIfFail();
        Assert.Equal(["A", "👩‍🔬", "e\u0301"], glyphs.Elements);
        Assert.Equal((side * 2, side * 2), (glyphs.Extent.Width, glyphs.Extent.Height));
    }

    [Theory]
    [InlineData("", 16d)]
    [InlineData("A\u2028", 16d)]
    [InlineData("👩‍🔬A👩‍🔬", 16d)]
    [InlineData("A\nB", 16d)]
    [InlineData("AB", 0d)]
    [InlineData("AB", -1d)]
    [InlineData("AB", double.NaN)]
    [InlineData("AB", double.PositiveInfinity)]
    [InlineData("ABC", 11_585.5d)]
    [InlineData("AB", 2_147_483_648d)]
    public void GlyphsRejectInvalidGraphemesCellsAndAtlasSizes(string characters, double cell) => _ = Expect.FailedReason(Tiling.Glyphs.Validated(characters, cell), ImagingReason.Range);
}
