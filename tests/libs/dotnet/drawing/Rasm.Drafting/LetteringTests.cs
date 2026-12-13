using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LetteringTests {

    // --- [STANDARDS_AND_THRESHOLDS]

    [Theory]
    [InlineData(593.99, 2.5)]
    [InlineData(594.00, 2.5)]
    [InlineData(594.01, 3.5)]
    public void Iso3098HeightSwitchesStrictlyAboveA2LongSide594Millimeters(double longMillimeters, double expectedMillimeters) {
        SheetSize custom = SheetSize.Custom.Validated("Probe", UnitsNet.Length.FromMillimeters(200), UnitsNet.Length.FromMillimeters(longMillimeters), DraftingConvention.Iso).ThrowIfFail();
        Assert.Equal(UnitsNet.Length.FromMillimeters(expectedMillimeters), LetteringStandard.Iso3098.Height(custom));
    }

    // --- [STYLE_METRICS]

    [Fact]
    public void StyleMetricsDerivesIso3098AndAsmeDimensionsAcrossScales() {
        DrawingScale oneToFifty = DrawingScale.Parse("1:50").ThrowIfFail();
        StyleMetrics isoA1 = new(SheetSize.Standard.A1, DraftingConvention.Iso, oneToFifty);

        Assert.Equal(UnitsNet.Length.FromMillimeters(3.5m), isoA1.Height);
        Assert.Equal(UnitsNet.Length.FromMillimeters(0.35m), isoA1.LineThickness);
        Assert.Equal(UnitsNet.Length.FromMillimeters(2.45m), isoA1.LowercaseHeight);
        Assert.Equal(UnitsNet.Length.FromMillimeters(0.7m), isoA1.CharacterSpacing);
        Assert.Equal(UnitsNet.Length.FromMillimeters(5.25m), isoA1.BaselineSpacing);
        Assert.Equal(UnitsNet.Length.FromMillimeters(17.5m), isoA1.Resolution);
        Assert.Equal(UnitsNet.Length.FromMillimeters(3.5m), isoA1.TerminatorLength);
        Assert.Equal(UnitsNet.Length.FromMillimeters(2.8m), isoA1.ExtensionOvershoot);
        Assert.Equal(UnitsNet.Length.FromMillimeters(2.8m), isoA1.ExtensionGap);
        Assert.Equal(UnitsNet.Length.FromMillimeters(10.5m), isoA1.DimensionLineSpacing);
        Assert.Equal(UnitsNet.Length.FromMillimeters(7m), isoA1.ReferenceLineLength);

        StyleMetrics asmeA = new(SheetSize.Standard.AnsiA, DraftingConvention.Asme, oneToFifty);
        StyleMetrics asmeE = new(SheetSize.Standard.AnsiE, DraftingConvention.Asme, oneToFifty);
        Assert.Equal(UnitsNet.Length.FromInches(0.12m), asmeA.Height);
        Assert.Equal(asmeA.Height, asmeE.Height);

        DraftingConvention dotConvention = DraftingConvention.Validated(
            UnitsNet.Length.FromMillimeters(20), UnitsNet.Length.FromMillimeters(10), rowsFromTop: true, columnsFromRight: false,
            LetteringStandard.Iso3098, Terminator.Dot, RevisionAlphabet.Iso, "ABCDEFGH",
            static (_, _, _) => []).ThrowIfFail();
        DrawingScale enlarging = DrawingScale.Parse("10:1").ThrowIfFail();
        StyleMetrics dotted = new(SheetSize.Standard.A4, dotConvention, enlarging);

        Assert.Equal(UnitsNet.Length.FromMillimeters(1.25m), dotted.TerminatorLength);
        Assert.Equal(UnitsNet.Length.FromMillimeters(0.025m), dotted.Resolution);
    }
}
