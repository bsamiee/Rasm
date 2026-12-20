using System.Globalization;
using CsCheck;
using Rasm.Testing;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Media;
using Rasm.Presentation.Rendering;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Tests.Rendering;
using Rasm.Presentation.Typography;
using SkiaSharp;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Presentation.Tests.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TypesettingTests(RasterFixture raster) {

    // --- [SHAPING]

    [Fact]
    public async Task ConcurrentPasswordFieldsPaintOneBarForEachUserPerceivedCharacter() {
        Look mask = RasterFixture.Styled(ViewStyle.Unpainted with {
            Face = new TextFace {
                Replacement = '|',
                LetterSpacing = 4f,
                Palette = [(ushort.MaxValue, new ColorValue.Fixed(Css.Red))],
            },
            Text = new ColorValue.Fixed(Css.Black),
        });
        string[] passwords = ["e\u0301👩🏽‍🚀", "🇫🇷🇬🇧a", "n\u0303각🇺🇳7", "👨‍👩‍👦👋🏿💡qZ"];

        int[] painted = await Fixtures.TogetherAsync([.. passwords.Select(password => fun(async () => {
            View.Text field = new([password]) { Style = mask };
            Composition composition = raster.Composed(field, SKRect.Create(320f, 48f));
            using SKImage image = await composition.Image(raster.Format, 2f).RunAsync(TestContext.Current.CancellationToken);
            using SKPixmap pixels = image.PeekPixels();

            return Enumerable.Range(0, image.Width)
                .Where(x => Enumerable.Range(0, image.Height).Any(y => pixels.GetPixelColor(x, y) is { Alpha: > 64, Red: < 64 }))
                .Select(static (x, index) => x - index).Distinct().Count();
        }))]);

        Assert.Equal([2, 3, 4, 5], painted);
    }

    [Fact]
    public void CaseStylingDrawsTheDottedCapitalIInATurkishHost() {
        CultureInfo turkish = CultureInfo.GetCultureInfo("tr-TR");
        HostAppearance host = raster.Host with { Format = new QuantityFormat(turkish) };
        Theme basis = Theme.Of(host);
        Theme declared = basis with { TypeScale = basis.TypeScale with { Face = basis.TypeScale.Face with { Size = 16f } } };
        SolvedTheme theme = (declared with {
            TypeScale = declared.TypeScale.Styled(TypeRole.Body, static style => style with { Case = TextCase.Upper }),
        }).Solved(host).ThrowIfFail();
        View.Text input = new(["i"]) { Role = Some(TypeRole.Body), VerticalAlignment = Fraction.Half };
        SolvedTheme plain = declared.Solved(host).ThrowIfFail();
        SKRect bounds = SKRect.Create(48f, 32f);
        SKImageInfo format = raster.Format;
        using SKImage actual = raster.Composed(input, bounds, theme).Image(format, 2f).Run();
        using SKImage reference = raster.Composed(input with { Spans = ["İ"] }, bounds, plain).Image(format, 2f).Run();
        using SKImage undotted = raster.Composed(input with { Spans = ["I"] }, bounds, plain).Image(format, 2f).Run();
        using SKPixmap actualPixels = actual.PeekPixels();
        using SKPixmap expectedPixels = reference.PeekPixels();
        using SKPixmap undottedPixels = undotted.PeekPixels();

        Assert.Equal(16f, theme.Typed(TypeRole.Body).Size);
        Assert.Equal(18f, theme.Typed(TypeRole.Heading).Size);
        Assert.Equal(expectedPixels.GetPixelSpan().ToArray(), actualPixels.GetPixelSpan().ToArray());
        Assert.False(expectedPixels.GetPixelSpan().SequenceEqual(undottedPixels.GetPixelSpan()));
    }

    // --- [COMPOSITION]

    [Fact]
    public void CommittingARevisedCompositionReplacesOnlyTheMarkedTextOfABackwardSelection() {
        TextSelection original = new("🌙old!", 5, 2);

        TextSelection committed = original.Composed("ni", 1).Composed("nihon", 3).Inserted("日本");

        Assert.Equal("🌙日本!", committed.Text);
        Assert.Equal(Some("🌙日本".Length), committed.Caret);
        Assert.True(committed.Marked.IsNone);
    }

    [Fact]
    public void AnEmptyCompositionClearsItsMarksAndClampsTheCaretAtTheInsertionPoint() {
        TextSelection selected = new("a🌙b", 3, 1);

        TextSelection cleared = selected.Composed("新", 1).Composed("", int.MaxValue);

        Assert.Equal("ab", cleared.Text);
        Assert.Equal(Some(1), cleared.Caret);
        Assert.True(cleared.Marked.IsNone);
    }

    // --- [SPANS]

    [Fact]
    public void CuttingAtUnsortedAndRepeatedOffsetsPreservesEveryCharactersStyle()
        => Gen.OneOf("alpha", "β", "🌙", "gamma", "").Array[1, 5]
            .Select(Gen.Int[-5, 33].Array[0, 10])
            .Sample(static (parts, rawOffsets) => {
                Span[] originals = [.. parts.Select(static (text, index) => new Span(text) { Role = int.IsEvenInteger(index) ? StyleRole.Code : StyleRole.Label })];
                Seq<Span> cut = Span.Cut(toSeq(originals), toSeq(rawOffsets));
                string text = string.Concat(parts);
                int[] boundaries = [.. originals.Select((_, index) => originals.Take(index).Sum(static span => span.Text.Length))
                    .Append(text.Length).Concat(rawOffsets.Where(offset => offset > 0 && offset < text.Length)).Distinct().Order()];

                Assert.Equal(originals.SelectMany(static span => span.Text.Select(code => (code, span.Role))),
                    cut.SelectMany(static span => span.Text.Select(code => (code, span.Role))));
                Assert.Equal(boundaries, cut.Scan(0, static (offset, piece) => offset + piece.Text.Length));
            });
}
