using System.Globalization;
using Xunit;

namespace Rasm.Unicode.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TextBoundariesTests {
    [Theory]
    [InlineData("ภาษาไทยง่ายนิดเดียว", new[] { 0, 4, 7, 11, 14, 19 })]
    [InlineData("今日は良い天気ですね", new[] { 0, 2, 3, 5, 7, 9, 10 })]
    [InlineData("دیوار ۱۲", new[] { 0, 5, 6, 8 })]
    public void WordsAreFoundWhetherOrNotTheirScriptWritesSpaces(string text, int[] expected)
        => Assert.Equal(toSeq(expected), TextBoundaries.Words(text));

    [Fact]
    public void AThaiLineCanEndBetweenItsWordsAndKeepsItsMarkWithTheLast()
        => Assert.Equal(Seq(0, 6, 10, 14), TextBoundaries.Lines("Hello ภาษาไทย!", CultureInfo.GetCultureInfo("th-TH")));
}
