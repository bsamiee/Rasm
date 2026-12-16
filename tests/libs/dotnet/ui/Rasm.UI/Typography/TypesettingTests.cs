using System.Globalization;
using CsCheck;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Topten.RichTextKit;
using Xunit;

namespace Rasm.UI.Tests.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TypesettingTests {

    // --- [CONCURRENT_SHAPING]

    [Fact]
    public async Task ConcurrentComposedOverSharedShapingMatchesSequentialOracle() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Cascade cascade = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel);

        Seq<string> samples = [
            "The quick brown fox jumps over the lazy dog repeatedly across wrapped lines.",
            "Sphinx of black quartz, judge my vow! 0123456789 punctuation & ligatures: fi fl.",
            "Pack my box with five dozen liquor jugs; typography must remain deterministic.",
            "How vexingly quick daft zebras jump while shaping runs concurrently on threads.",
            "Jackdaws love my big sphinx of quartz — break iterator and HarfBuzz buffer check.",
            "Waltz, bad nymph, for quick jigs vex across narrow columns and line boundaries.",
            "Glib jocks quiz nymph to vex dwarf under heavy parallel layout measurement.",
            "Bright vixens jump; dozy fowl quack with identical glyph clusters every run.",
        ];

        Seq<(int LineCount, Seq<ushort> Glyphs, float Width)> expected = samples.Map(sample =>
            Snapshot(Composed(shaping, cascade, new View.Text([sample]), CultureInfo.InvariantCulture).At(160f))).Strict();

        Task[] workers = [.. Enumerable.Range(0, 8).Select(worker => Task.Run(() =>
            Assert.All(Enumerable.Range(worker, 20).Select(round => round % samples.Count), index => {
                (int lineCount, Seq<ushort> glyphs, float width) =
                    Snapshot(Composed(shaping, cascade, new View.Text([samples[index]]), CultureInfo.InvariantCulture).At(160f));
                Assert.Equal(expected[index].LineCount, lineCount);
                Assert.Equal(expected[index].Glyphs, glyphs);
                Assert.Equal(expected[index].Width, width, precision: 2);
            }), TestContext.Current.CancellationToken))];

        await Task.WhenAll(workers);

        static (int LineCount, Seq<ushort> Glyphs, float Width) Snapshot(Typeset set)
            => (set.Lines.Count, set.Lines.Bind(static line => line.Runs.Bind(static held => toSeq(held.Run.Glyphs.ToArray()))).Strict(), set.Size.Width);
    }

    // --- [WRAPPING_ELISION_AND_HIT_TESTING]

    [Theory]
    [InlineData(0f, false, true)]
    [InlineData(0.5f, true, true)]
    [InlineData(1f, true, false)]
    public void ParagraphElidesSingleLineAcrossTruncationAnchors(float truncation, bool keepsPrefix, bool keepsSuffix) {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Cascade cascade = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel);

        View.Text text = new(["This is a deliberately long sentence that cannot fit inside eighty pixels"]) {
            Layout = new TextLayout { MaxLines = 1, Truncation = Fraction.Validated(truncation).ThrowIfFail() },
        };
        Typeset set = Composed(shaping, cascade, text, CultureInfo.InvariantCulture).At(80f);

        Assert.True(set.Truncated);
        Typeset.Line onlyLine = Assert.Single(set.Lines);
        (Typeset.Run _, float markerX) = Assert.Single(onlyLine.Runs.Filter(static held => held.Run.Kind is FontRunKind.Ellipsis));
        Assert.Equal(keepsPrefix, onlyLine.Runs.Exists(held => held.Run.Kind is FontRunKind.Normal && held.X < markerX));
        Assert.Equal(keepsSuffix, onlyLine.Runs.Exists(held => held.Run.Kind is FontRunKind.Normal && held.X > markerX));
        Assert.True(set.Size.Width <= 80.5f);
    }

    [Fact]
    public void TypesetHitTestRoundTripsCaretPositions() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Cascade cascade = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel);

        Typeset ascii = Composed(shaping, cascade, new View.Text(["Hello world"]), CultureInfo.InvariantCulture).At(float.PositiveInfinity);
        Typeset.Line line = Assert.Single(ascii.Lines);
        Typeset.Run run = line.Runs[0].Run;
        float midY = line.Metrics.Height / 2f;
        Assert.All(Range(0, 12), index => {
            float x = line.Runs[0].X + run.Caret(index);
            HitTestResult hit = ascii.HitTest(new SKPoint(x + 0.1f, midY));
            Assert.InRange(Math.Abs(hit.ClosestCodePointIndex - index), 0, 1);
        });
    }

    [Fact]
    public void CaretCountsCodePointsPastAnAstralCharacter() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Cascade cascade = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel);

        Typeset set = Composed(shaping, cascade, new View.Text(["\U0001F600ab"]), CultureInfo.InvariantCulture).At(float.PositiveInfinity);
        Seq<float> carets = Seq(0, 2, 3, 4).Map(index => set.Caret(index).Left).Strict();

        Assert.True(carets.Zip(carets.Tail).ForAll(static pair => pair.First < pair.Second));
        Assert.Equal(set.Size.Width, carets[3], precision: 1);
    }

    [Fact]
    public void CaretSitsOnTheWrappedLineHoldingItsIndex() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Cascade cascade = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel);
        string written = "alpha beta gamma delta epsilon zeta";

        Typeset set = Composed(shaping, cascade, new View.Text([written]), CultureInfo.InvariantCulture).At(60f);

        Assert.True(set.Lines.Count > 1);
        Assert.Equal(set.Lines.Last.Map(static line => line.Y).IfNone(float.NaN), set.Caret(written.Length).Top);
    }

    [Fact]
    public void NumberInsideArabicInsideEnglishReadsInVisualOrder() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Cascade cascade = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel);

        Typeset set = Composed(shaping, cascade, new View.Text(["abc \u0645\u0631\u062D\u0628\u0627 123 \u0639\u0627\u0644\u0645 def"]), CultureInfo.InvariantCulture)
            .At(float.PositiveInfinity);
        Typeset.Line line = Assert.Single(set.Lines);
        Seq<float> placed = Seq(0, 14, 10, 4, 19).Map(point => line.Runs.Find(held => point >= held.Run.Text.Start && point < held.Run.End).Map(static held => held.X).IfNone(float.NaN)).Strict();

        Assert.True(placed.Zip(placed.Tail).ForAll(static pair => pair.First < pair.Second));
    }

    [Fact]
    public void PasswordMaskCountsGraphemeClustersAndOutlineAndAlongDrawText() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Cascade cascade = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel);
        StyleSheet maskedSheet = new(HashMap((StyleRole.Field, new ViewStyle { Face = new TextFace { Replacement = '•' } })));
        View.Text secret = new(["a😀b"]) { Style = new(StyleRole.Field) { Rules = maskedSheet } };

        Typeset masked = Composed(shaping, cascade.Entered(secret), secret, CultureInfo.InvariantCulture).At(float.PositiveInfinity);
        Typeset.Line maskedLine = Assert.Single(masked.Lines);
        Assert.Equal(3, maskedLine.Runs.Sum(static held => held.Run.Glyphs.Length));

        Typeset normal = Composed(shaping, cascade, new View.Text(["Rasm UI"]), CultureInfo.InvariantCulture).At(float.PositiveInfinity);
        Assert.True(normal.At(Baseline.First).IsSome);

        using SKPath outline = Typesetting.Outline(normal);
        Assert.False(outline.Bounds.IsEmpty);

        using SKPathBuilder pathBuilder = new();
        pathBuilder.MoveTo(0f, 50f);
        pathBuilder.QuadTo(100f, 0f, 200f, 50f);
        using SKPath curve = pathBuilder.Detach();
        Option<SKTextBlob> along = Typesetting.Along(normal, curve, 0f);
        Assert.True(along.IsSome);
        along.IfSome(static blob => blob.Dispose());
    }

    private static Paragraph Composed(Shaping shaping, Cascade cascade, View.Text text, CultureInfo culture)
        => new(Typesetting.Composed(shaping, cascade, text, None, culture).Passage);

    // --- [SPAN]

    [Fact]
    public void CutConservesTextAcrossArbitraryDuplicateAndOutOfBoundsOffsets()
        => Gen.OneOf("alpha", "beta", "gamma", "delta", "").Array[1, 5]
            .Select(Gen.Int[-5, 35].Array[0, 10])
            .Sample(static (parts, rawOffsets) => {
                Seq<Span> runs = toSeq(parts).Map(static text => new Span(text) { Role = StyleRole.Code }).Strict();
                string original = string.Concat(parts);
                Seq<Span> cut = Span.Cut(runs, toSeq(rawOffsets));

                Assert.Equal(original, string.Concat(cut.Map(static piece => piece.Text)), StringComparer.Ordinal);
                Assert.True(cut.ForAll(static piece => piece.Text.Length > 0 && piece.Role == Some(StyleRole.Code)));
                Seq<int> boundaries = cut.Scan(0, static (offset, piece) => offset + piece.Text.Length);
                Assert.All(rawOffsets.Where(offset => offset > 0 && offset < original.Length), offset => Assert.Contains(offset, boundaries));
            });
}
