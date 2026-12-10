using System.Globalization;
using CsCheck;
using HarfBuzzSharp;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.UI.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TypographyTests {

    // --- [SPANS_AND_FACES]

    [Fact]
    public void SpanCutConservesTextAcrossArbitraryDuplicateAndOutOfBoundsOffsets() =>
        Gen.OneOf("alpha", "beta", "gamma", "delta", "").Array[1, 5]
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

    [Fact]
    public void TextFaceObeysMonoidLaws() {
        Gen<TextFace> faceGen = Gen.OneOf("Helvetica", "Menlo", "Georgia").Null()
            .Select(Gen.Bool, Gen.Float[1f, 2f], Gen.UInt[0, 1], static (family, italic, lineHeight, tnum) =>
                new TextFace {
                    Family = Optional(family),
                    Italic = italic ? Some(value: true) : None,
                    LineHeight = Some(lineHeight),
                    Features = tnum is 1 ? HashMap((Tag.Parse("tnum"), 1u)) : HashMap<Tag, uint>(),
                });

        faceGen.Select(faceGen, faceGen).Sample(static (a, b, c) => {
            Assert.Equal(a, TextFace.Empty.Combine(a));
            Assert.Equal(a, a.Combine(TextFace.Empty));
            Assert.Equal(a.Combine(b).Combine(c), a.Combine(b.Combine(c)));
        });
    }

    // --- [CONCURRENT_SHAPING]

    [Fact]
    public async Task ConcurrentTypesettingOverSharedShapingMatchesSequentialOracle() {
        using Shaping shaping = new();
        Theme theme = CoreStateTests.DefaultTheme();
        Cascade cascade = Cascade.Root(theme, StyleSheet.Base, StyleRole.Window);
        TextStyle style = Typesetting.Resolve(shaping, cascade, cascade.Enclosing);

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
            Snapshot(Typesetting.Set(shaping, new View.Text([sample]), cascade, style, 160f, CultureInfo.InvariantCulture))).Strict();

        Task[] workers = [.. Enumerable.Range(0, 8).Select(worker => Task.Run(() => {
            for (int round = 0; round < 20; round++) {
                int index = (worker + round) % samples.Count;
                (int lineCount, Seq<ushort> glyphs, float width) =
                    Snapshot(Typesetting.Set(shaping, new View.Text([samples[index]]), cascade, style, 160f, CultureInfo.InvariantCulture));
                Assert.Equal(expected[index].LineCount, lineCount);
                Assert.Equal(expected[index].Glyphs, glyphs);
                Assert.Equal(expected[index].Width, width, precision: 2);
            }
        }, TestContext.Current.CancellationToken))];

        await Task.WhenAll(workers);

        static (int LineCount, Seq<ushort> Glyphs, float Width) Snapshot(Typeset set) =>
            (set.Lines.Count, set.Lines.Bind(static line => line.Runs.Bind(static held => toSeq(held.Run.Glyphs.ToArray()))).Strict(), set.Size.Width);
    }

    // --- [WRAPPING_ELISION_AND_HIT_TESTING]

    [Theory]
    [InlineData(0f, false, true)]
    [InlineData(0.5f, true, true)]
    [InlineData(1f, true, false)]
    public void TypesettingElidesSingleLineAcrossTruncationAnchors(float truncation, bool keepsPrefix, bool keepsSuffix) {
        using Shaping shaping = new();
        Theme theme = CoreStateTests.DefaultTheme();
        Cascade cascade = Cascade.Root(theme, StyleSheet.Base, StyleRole.Window);
        TextStyle style = Typesetting.Resolve(shaping, cascade, cascade.Enclosing);

        View.Text text = new(["This is a deliberately long sentence that cannot fit inside eighty pixels"]) {
            MaxLines = 1,
            Truncation = Fraction.Validated(truncation).ThrowIfFail(),
        };
        Typeset set = Typesetting.Set(shaping, text, cascade, style, 80f, CultureInfo.InvariantCulture);

        Assert.True(set.Truncated);
        Typeset.Line onlyLine = Assert.Single(set.Lines);
        (Typeset.Run _, float markerX) = Assert.Single(onlyLine.Runs.Filter(static held => held.Run.Kind is FontRunKind.Ellipsis));
        Assert.Equal(keepsPrefix, onlyLine.Runs.Exists(held => held.Run.Kind is FontRunKind.Normal && held.X < markerX));
        Assert.Equal(keepsSuffix, onlyLine.Runs.Exists(held => held.Run.Kind is FontRunKind.Normal && held.X > markerX));
        Assert.True(set.Size.Width <= 80.5f);
    }

    [Fact]
    public void TypesettingHitTestRoundTripsCaretPositionsAndSupportsBidi() {
        using Shaping shaping = new();
        Theme theme = CoreStateTests.DefaultTheme();
        Cascade cascade = Cascade.Root(theme, StyleSheet.Base, StyleRole.Window);
        TextStyle style = Typesetting.Resolve(shaping, cascade, cascade.Enclosing);

        Typeset ascii = Typesetting.Set(shaping, new View.Text(["Hello world"]), cascade, style, float.PositiveInfinity, CultureInfo.InvariantCulture);
        Typeset.Line line = Assert.Single(ascii.Lines);
        Typeset.Run run = line.Runs[0].Run;
        float midY = line.Metrics.Height / 2f;
        Assert.All(Range(0, 12), index => {
            float x = line.Runs[0].X + run.Caret(index);
            HitTestResult hit = ascii.HitTest(new SKPoint(x + 0.1f, midY));
            Assert.InRange(Math.Abs(hit.ClosestCodePointIndex - index), 0, 1);
        });

        Typeset bidi = Typesetting.Set(shaping, new View.Text(["Hello مرحبا world"]), cascade, style, 200f, new CultureInfo("ar"));
        Assert.NotEmpty(bidi.Lines);
        Assert.True(bidi.Size.Width > 0f && bidi.Size.Height > 0f);
    }

    [Fact]
    public void TypesettingPasswordMaskCountsGraphemeClustersAndProducesOutlinesAndPathText() {
        using Shaping shaping = new();
        Theme theme = CoreStateTests.DefaultTheme();
        StyleSheet maskedSheet = new(HashMap((StyleRole.Field, new ViewStyle { Face = new TextFace { Replacement = '•' } })));
        Cascade cascade = Cascade.Root(theme, maskedSheet, StyleRole.Window);
        RoleStyle fieldStyle = cascade.Resolve(StyleRole.Field, []);
        TextStyle style = Typesetting.Resolve(shaping, cascade, fieldStyle);

        Typeset masked = Typesetting.Set(shaping, new View.Text(["a😀b"]), cascade, style, float.PositiveInfinity, CultureInfo.InvariantCulture);
        Typeset.Line maskedLine = Assert.Single(masked.Lines);
        Assert.Equal(3, maskedLine.Runs.Fold(0, static (sum, held) => sum + held.Run.Glyphs.Length));

        TextStyle plainStyle = Typesetting.Resolve(shaping, cascade, cascade.Enclosing);
        Typeset normal = Typesetting.Set(shaping, new View.Text(["Rasm UI"]), cascade, plainStyle, float.PositiveInfinity, CultureInfo.InvariantCulture);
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
}
