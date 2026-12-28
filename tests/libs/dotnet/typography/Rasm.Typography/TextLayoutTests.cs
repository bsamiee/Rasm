using System.Globalization;
using Xunit;

namespace Rasm.Typography.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TextLayoutTests {
    private static readonly TextStyle s_face = new() { Size = 13f };

    [Fact]
    public void AJustifiedLineWithoutSpacesFillsItsWidthAndTheLastLineKeepsItsOwn() {
        using FontCollection fonts = new();

        TextLayout layout = fonts.Layout(["古い窯で焼かれた煉瓦は赤や茶に染まり一つ一つが自分の顔を持っているので同じものは二つとない"], s_face, CultureInfo.GetCultureInfo("ja-JP"),
            new ParagraphStyle { Alignment = TextAlignment.Justified }, width: 180f);

        Assert.True(layout.Lines.Count > 2);
        Assert.All(layout.Lines.Init, line => Assert.Equal(layout.Width, line.Width, 0.05f));
        Assert.True(layout.Lines.Last.Exists(line => line.Width < layout.Width));
    }

    [Fact]
    public void ATabAfterAWrapIsMeasuredFromTheStartOfItsLine() {
        using FontCollection fonts = new();
        TextStyle face = s_face with { Tab = 8 };
        TextLayout alone = fonts.Layout(["b\tc"], face, CultureInfo.InvariantCulture);
        float width = fonts.Layout(["aaaa aaaa aaaa"], face, CultureInfo.InvariantCulture).Size.Width + 1f;

        TextLayout wrapped = fonts.Layout(["aaaa aaaa aaaa b\tc"], face, CultureInfo.InvariantCulture, width: width);

        Assert.Equal(2, wrapped.Lines.Count);
        Assert.Equal(alone.Caret(2).Primary.Left, wrapped.Caret(17).Primary.Left, 0.05f);
    }
}
