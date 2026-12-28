using System.Globalization;
using Xunit;

namespace Rasm.Typography.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TextLayoutTests {
    [Theory]
    [InlineData("fa-IR", "آجرهای نسوز در کوره‌های سنتی با رنگ‌های سرخ و قهوه‌ای پخته می‌شوند و هر یک چهرهٔ خود را دارند")]
    [InlineData("en-US", "Bricks fired in an old kiln come out red and brown and every one of them keeps a face of its own")]
    public void AJustifiedLineFillsItsWidthAndTheLastLineKeepsItsOwn(string language, string words) {
        using FontCollection fonts = new();

        TextLayout layout = fonts.Layout([words], new TextFace { Size = 13f }, CultureInfo.GetCultureInfo(language),
            new ParagraphStyle { Alignment = TextAlignment.Justified }, width: 180f);

        Assert.True(layout.Lines.Count > 2);
        Assert.All(layout.Lines.Init, line => Assert.Equal(layout.Width, line.Width, 0.05f));
        Assert.True(layout.Lines.Last.Exists(line => line.Width < layout.Width));
    }
}
