using System.Globalization;
using Xunit;

namespace Rasm.Typography.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TextLayoutTests {
    private static readonly TextStyle s_face = new() { Size = 13f };

    [Theory]
    [InlineData("fa-IR", "آجرهای نسوز در کوره‌های سنتی با رنگ‌های سرخ و قهوه‌ای پخته می‌شوند و هر یک چهرهٔ خود را دارند")]
    [InlineData("en-US", "Bricks fired in an old kiln come out red and brown and every one of them keeps a face of its own")]
    [InlineData("ja-JP", "古い窯で焼かれた煉瓦は赤や茶に染まり一つ一つが自分の顔を持っているので同じものは二つとない")]
    public void AJustifiedLineFillsItsWidthAndTheLastLineKeepsItsOwn(string language, string words) {
        using FontCollection fonts = new();

        TextLayout layout = fonts.Layout([words], s_face, CultureInfo.GetCultureInfo(language), new ParagraphStyle { Alignment = TextAlignment.Justified }, width: 180f);

        Assert.True(layout.Lines.Count > 2);
        Assert.All(layout.Lines.Init, line => Assert.Equal(layout.Width, line.Width, 0.05f));
        Assert.True(layout.Lines.Last.Exists(line => line.Width < layout.Width));
    }

    [Fact]
    public void ATitleFillsItsBoxByKashidaAloneAndItsOutlineKeepsOnePieceForEachJoinedGroup() {
        using FontCollection fonts = new();
        Seq<TextRun> title = ["برج میلاد ", "Milad Tower"];
        CultureInfo persian = CultureInfo.GetCultureInfo("fa-IR");
        TextLayout natural = fonts.Layout(title, s_face, persian);

        TextLayout filled = fonts.Layout(title, s_face, persian, new ParagraphStyle { Alignment = TextAlignment.JustifiedAll, KashidaShare = 1f }, natural.Size.Width + 60f);

        Assert.Equal(filled.Width, Assert.Single(filled.Lines).Width, 0.05f);
        Assert.Equal(Latin(natural), Latin(filled), 0.05f);
        Assert.Equal(natural.ToVectorPath().Subpaths.Count, filled.ToVectorPath().Subpaths.Count);

        static float Latin(TextLayout layout) => layout.Boxes.Filter(static box => box.Run is 1).Sum(static box => box.Box.Width);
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
