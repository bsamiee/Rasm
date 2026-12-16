using CsCheck;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using Xunit;

namespace Rasm.UI.Tests.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SpanTests {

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
