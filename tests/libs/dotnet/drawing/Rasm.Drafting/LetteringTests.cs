using UnitsNet;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LetteringTests {
    [Fact]
    public void EachLetteringFormSpacesItsStrokesAndLinesInTheIso3098ProportionsOfItsCapitalHeight()
        => Assert.All(Seq<(LetteringForm Form, int Parts, int Lowercase, int Baseline)>((LetteringForm.TypeA, 14, 10, 21), (LetteringForm.TypeB, 10, 7, 15)), static row => {
            StyleMetrics style = new(SheetSize.Standard.A3, DraftingConvention.Iso, DrawingScale.Validated(1).ThrowIfFail(), row.Form);

            Assert.Equal(style.Height * QuantityValue.FromTerms(1, row.Parts), style.LineThickness);
            Assert.Equal(style.Height * QuantityValue.FromTerms(row.Lowercase, row.Parts), style.LowercaseHeight);
            Assert.Equal(style.Height * QuantityValue.FromTerms(2, row.Parts), style.CharacterSpacing);
            Assert.Equal(style.Height * QuantityValue.FromTerms(row.Baseline, row.Parts), style.BaselineSpacing);
        });
}
