using System.Globalization;
using Rasm.UI.Controls;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using Xunit;

namespace Rasm.UI.Tests.Controls;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SearchTests {

    [Fact]
    public void SearchFoldsCaseAndDiacriticsSupportsWildcardsAndConservesMarkedText() {
        CultureInfo culture = CultureInfo.InvariantCulture;
        Search accented = Search.Of("cafe");
        Assert.True(accented.Matches("CAFÉ Latte", culture));
        Assert.False(accented.Matches("Espresso", culture));

        Search wildcard = Search.Of("r*me");
        Assert.True(wildcard.Matches("Résumé", culture));
        Seq<Span> marked = wildcard.Marked("My Résumé File", culture);
        Assert.Equal("My Résumé File", string.Concat(marked.Map(static span => span.Text)), StringComparer.Ordinal);
        Assert.Equal(2, marked.Filter(static span => span.Role == Some(StyleRole.Mark)).Count);

        Seq<Span> unmatched = wildcard.Marked("Plain Text", culture);
        Span single = Assert.Single(unmatched);
        Assert.Equal("Plain Text", single.Text, StringComparer.Ordinal);
        Assert.True(single.Role.IsNone);
    }
}
