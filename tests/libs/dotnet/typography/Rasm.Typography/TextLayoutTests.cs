using System.Globalization;
using System.Text;
using Rasm.Unicode;
using SkiaSharp;
using Xunit;

namespace Rasm.Typography.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TextLayoutTests {
    private static readonly TextStyle s_face = new() { Size = 13f };

    [Theory]
    [InlineData("e\u0301", "|")]
    [InlineData("🇫🇷", "|")]
    [InlineData("👩🏽‍🚀", "|")]
    [InlineData("👩🏽‍🚀", "🔒")]
    public void AMaskedGraphemeTakesOneCellAndKeepsItsWholeSourceRange(string grapheme, string replacement) {
        using FontCatalog fonts = new();
        TextStyle mask = s_face with { Replacement = Rune.GetRuneAt(replacement, 0) };
        TextLayout reference = fonts.Layout(["abc"], mask, CultureInfo.InvariantCulture);
        TextLayout layout = fonts.Layout([$"a{grapheme}b"], mask, CultureInfo.InvariantCulture);
        int end = 1 + grapheme.Length;

        Assert.Equal(grapheme.Length, TextBoundaries.Next(layout.Text.AsSpan(1)));
        Assert.Equal(reference.Size.Width, layout.Size.Width, 0.05f);
        Assert.Equal(3, layout.Glyphs.Sum(static held => held.Run.Glyphs.Length));
        Assert.All(Enumerable.Range(1, grapheme.Length), offset => Assert.Equal((1, end), layout.CharacterRange(offset)));
        Seq<int> boundaries = TextBoundaries.Graphemes(layout.Text);
        Assert.Equal(1..end, TextBoundaries.Covering(boundaries, 2..^1));
        Assert.Equal(1..end, TextBoundaries.Covering(boundaries, 1..^2));
        SKRect cell = Assert.Single(layout.Selection(1, end));
        Assert.Equal(1, Assert.Single(layout.CharacterAt(new SKPoint(cell.MidX, cell.MidY)).ToSeq()));
        Assert.Equal(reference.Caret(2).Primary.Left, layout.Caret(end).Primary.Left, 0.05f);
    }

    [Fact]
    public void APathLabelContinuesOnTheNextContourAtTheGivenNormalOffset() {
        using FontCatalog fonts = new();
        TextLayout layout = fonts.Layout(["abc"], s_face, CultureInfo.InvariantCulture);
        using SKPathBuilder builder = new();
        builder.MoveTo(0, 0);
        builder.LineTo(1, 0);
        builder.MoveTo(20, 60);
        builder.LineTo(200, 60);
        using SKPath path = builder.Detach();
        using SKTextBlob baseline = Assert.Single(layout.Along(path, 1f).ToSeq());
        using SKTextBlob shifted = Assert.Single(layout.Along(path, 1f, 8f).ToSeq());

        Assert.Equal(baseline.Bounds.MidY + 8f, shifted.Bounds.MidY, 0.01f);
    }

    [Fact]
    public void ParagraphDirectionChangesAfterBothCharactersOfABreak() {
        using FontCatalog fonts = new();
        const string Text = "A برج\r\nبرج A";
        TextLayout layout = fonts.Layout([Text], s_face, CultureInfo.InvariantCulture);
        int next = Text.IndexOf('\n', StringComparison.Ordinal) + 1;

        Assert.All(Enumerable.Range(0, next), offset => Assert.Equal(TextDirection.LeftToRight, layout.DirectionAt(offset)));
        Assert.All(Enumerable.Range(next, Text.Length - next), offset => Assert.Equal(TextDirection.RightToLeft, layout.DirectionAt(offset)));
    }

    [Fact]
    public void AJustifiedLineWithoutSpacesFillsItsWidthAndTheLastLineKeepsItsOwn() {
        using FontCatalog fonts = new();

        TextLayout layout = fonts.Layout(["古い窯で焼かれた煉瓦は赤や茶に染まり一つ一つが自分の顔を持っているので同じものは二つとない"], s_face, CultureInfo.GetCultureInfo("ja-JP"),
            new ParagraphStyle { Alignment = TextAlignment.Justified }, width: 180f);

        Assert.True(layout.Lines.Count > 2);
        Assert.All(layout.Lines.Init, line => Assert.Equal(layout.Width, line.Width, 0.05f));
        Assert.True(layout.Lines.Last.Exists(line => line.Width < layout.Width));
    }

    [Fact]
    public void ATabAfterAWrapIsMeasuredFromTheStartOfItsLine() {
        using FontCatalog fonts = new();
        TextStyle face = s_face with { Tab = 8 };
        TextLayout alone = fonts.Layout(["b\tc"], face, CultureInfo.InvariantCulture);
        float width = fonts.Layout(["aaaa aaaa aaaa"], face, CultureInfo.InvariantCulture).Size.Width + 1f;

        TextLayout wrapped = fonts.Layout(["aaaa aaaa aaaa b\tc"], face, CultureInfo.InvariantCulture, width: width);

        Assert.Equal(2, wrapped.Lines.Count);
        Assert.Equal(alone.Caret(2).Primary.Left, wrapped.Caret(17).Primary.Left, 0.05f);
    }
}
