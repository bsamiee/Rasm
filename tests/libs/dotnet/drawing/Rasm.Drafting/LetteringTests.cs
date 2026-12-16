using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LetteringTests {
    [Theory]
    [InlineData(594, 25)]
    [InlineData(595, 35)]
    public void TheModelStrokePrintsAtOneTenthOfTheIsoCapitalHeightOnEitherSideOfA2(int width, int hundredths) {
        SheetSize sheet = SheetSize.Custom.Validated("Foldout", UnitsNet.Length.FromMillimeters(width), UnitsNet.Length.FromMillimeters(210), DraftingConvention.Iso).ThrowIfFail();
        StyleMetrics style = new(sheet, sheet.Convention, DrawingScale.Parse("1:50").ThrowIfFail());

        Assert.Equal(UnitsNet.Length.FromMillimeters(hundredths * 0.5m), style.Resolution);
    }
}
