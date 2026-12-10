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
        SheetSize custom = SheetSize.Custom.Validated("Probe", Length.FromMillimeters(200), Length.FromMillimeters(longMillimeters), DraftingConvention.Iso).ThrowIfFail();
        Assert.Equal(Length.FromMillimeters(expectedMillimeters), LetteringStandard.Iso3098.Height(custom));
    }

    [Fact]
    public void StandardsHoldDocumentedHeightsZoneHeightsAndForms() {
        Assert.Equal(Length.FromMillimeters(3.5m), LetteringStandard.Iso3098.ZoneHeight);
        Assert.Equal(LetteringForm.TypeB, LetteringStandard.Iso3098.Form);
        Assert.Equal(Length.FromMillimeters(2.5m), LetteringStandard.Iso3098.Height(SheetSize.Standard.A4));
        Assert.Equal(Length.FromMillimeters(2.5m), LetteringStandard.Iso3098.Height(SheetSize.Standard.A2));
        Assert.Equal(Length.FromMillimeters(3.5m), LetteringStandard.Iso3098.Height(SheetSize.Standard.A1));
        Assert.Equal(Length.FromMillimeters(3.5m), LetteringStandard.Iso3098.Height(SheetSize.Standard.A0));

        Assert.Equal(Length.FromInches(0.24m), LetteringStandard.AsmeY142.ZoneHeight);
        Assert.Equal(LetteringForm.TypeB, LetteringStandard.AsmeY142.Form);
        Assert.Equal(Length.FromInches(0.12m), LetteringStandard.AsmeY142.Height(SheetSize.Standard.AnsiA));
        Assert.Equal(Length.FromInches(0.12m), LetteringStandard.AsmeY142.Height(SheetSize.Standard.AnsiE));
    }

    // --- [STYLE_METRICS]

    [Fact]
    public void StyleMetricsDerivesIso3098AndAsmeDimensionsAcrossScales() {
        DrawingScale oneToFifty = DrawingScale.Parse("1:50").ThrowIfFail();
        StyleMetrics isoA1 = new(SheetSize.Standard.A1, DraftingConvention.Iso, oneToFifty);

        Assert.Equal(Length.FromMillimeters(3.5m), isoA1.Height);
        Assert.Equal(Length.FromMillimeters(0.35m), isoA1.LineThickness);
        Assert.Equal(Length.FromMillimeters(2.45m), isoA1.LowercaseHeight);
        Assert.Equal(Length.FromMillimeters(0.7m), isoA1.CharacterSpacing);
        Assert.Equal(Length.FromMillimeters(5.25m), isoA1.BaselineSpacing);
        Assert.Equal(Length.FromMillimeters(17.5m), isoA1.Resolution);
        Assert.Equal(Length.FromMillimeters(3.5m), isoA1.TerminatorLength);
        Assert.Equal(Length.FromMillimeters(2.8m), isoA1.ExtensionOvershoot);
        Assert.Equal(Length.FromMillimeters(2.8m), isoA1.ExtensionGap);
        Assert.Equal(Length.FromMillimeters(10.5m), isoA1.DimensionLineSpacing);
        Assert.Equal(Length.FromMillimeters(7m), isoA1.ReferenceLineLength);

        DraftingConvention dotConvention = DraftingConvention.Validated(
            Length.FromMillimeters(20), Length.FromMillimeters(10), rowsFromTop: true, columnsFromRight: false,
            LetteringStandard.Iso3098, Terminator.Dot, RevisionAlphabet.Iso, "ABCDEFGH",
            static (_, _, _) => []).ThrowIfFail();
        DrawingScale enlarging = DrawingScale.Parse("10:1").ThrowIfFail();
        StyleMetrics dotted = new(SheetSize.Standard.A4, dotConvention, enlarging);

        Assert.Equal(Length.FromMillimeters(1.25m), dotted.TerminatorLength);
        Assert.Equal(Length.FromMillimeters(0.025m), dotted.Resolution);
    }
}
