using System.Globalization;
using Xunit;

namespace Rasm.Unicode.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VisualOrderTests {
    [Theory]
    [InlineData("سلام", "\uFEE1\uFEFC\uFEB3")]
    [InlineData("می\u200Cشود", "\uFEA9\uFEEE\uFEB7\uFBFD\uFEE3")]
    [InlineData("دیوار (A)\nWall", "(A) \uFEAD\uFE8D\uFEEE\uFBFE\uFEA9\nWall")]
    [InlineData("گچ: \u2068Brick 12\u2069.", ".Brick 12 :\uFB7B\uFB94")]
    [InlineData("سلام\u2028خوب", "\uFEE1\uFEFC\uFEB3\u2028\uFE8F\uFEEE\uFEA7")]
    [InlineData("مُد", "\uFEAA\uFEE3\u064F")]
    [InlineData("Wall (A) 12", "Wall (A) 12")]
    public void ARendererThatDrawsOneGlyphPerCharacterFromLeftToRightShowsEachLineAsItReads(string text, string expected)
        => Assert.Equal(expected, VisualOrder.Of(text, CultureInfo.GetCultureInfo("fa-IR")));
}
