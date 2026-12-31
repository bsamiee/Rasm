using CsCheck;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using UnitsNet;
using Xunit;

namespace Rasm.Drafting.Tests.Linework;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LinesTests {

    // --- [PATTERNS]

    [Fact]
    public void ARoundPenLeavesDashesOfTwelveWidthsThreeApartAndADotOfOneTouch() {
        LineWidth pen = LineWidth.Width035;

        Assert.Equal([pen.Width * 11, pen.Width * -4], toSeq(LineType.Dashed.Pattern(pen, rounded: true)));
        Assert.Equal([UnitsNet.Length.Zero, pen.Width * -4], toSeq(LineType.Dotted.Pattern(pen, rounded: true)));
    }

    [Fact]
    public void AFittedLineOpensAndClosesOnAWholeDash()
        => Gen.Int[1, 5_000].Sample(static tenths => {
            StrokeStyle hidden = LineGroup.Group050.Stroke(LineRole.Hidden);
            UnitsNet.Length span = UnitsNet.Length.FromMillimeters(tenths / 10m);
            double cycles = ((span / hidden.FitScale(span).IfNone(QuantityValue.Zero) - hidden.Pattern.Head) / hidden.Period).ToDouble();

            Assert.Equal(double.Max(1d, double.Round(cycles, MidpointRounding.ToEven)), cycles, 1e-9);
        });

    [Fact]
    public void ADashedLineRepeatsEveryFifteenWidthsAndGrowsWithTheModel() {
        StrokeStyle hidden = LineGroup.Group050.Stroke(LineRole.Hidden);
        StrokeStyle outline = LineGroup.Group050.Stroke(LineRole.Outline);

        Assert.Equal((UnitsNet.Length.FromMillimeters(3.75m), UnitsNet.Length.Zero), (hidden.Period, outline.Period));
        Assert.Equal([UnitsNet.Length.FromMillimeters(150), UnitsNet.Length.FromMillimeters(-37.5m)], toSeq(hidden.PatternAt(DrawingScale.FromTerms(1, 50).ThrowIfFail())));
        Assert.True(outline.FitScale(UnitsNet.Length.FromMillimeters(50)).IsNone);
        Assert.True(hidden.FitScale(UnitsNet.Length.Zero).IsNone);
    }

    // --- [WIDTHS]

    [Fact]
    public void EachIso128LineGroupPairsItsWideLineWithTheNarrowAndExtraWideWidthsOfTheStandard()
        => Assert.All(Seq<(LineGroup Group, decimal Narrow, decimal Wide, decimal ExtraWide)>(
            (LineGroup.Group025, 0.13m, 0.25m, 0.5m), (LineGroup.Group035, 0.18m, 0.35m, 0.7m), (LineGroup.Group050, 0.25m, 0.5m, 1m),
            (LineGroup.Group070, 0.35m, 0.7m, 1.4m), (LineGroup.Group100, 0.5m, 1m, 2m)), static row =>
            Assert.Equal(
                (UnitsNet.Length.FromMillimeters(row.Narrow), UnitsNet.Length.FromMillimeters(row.Wide), UnitsNet.Length.FromMillimeters(row.ExtraWide)),
                (row.Group.Narrow.Width, row.Group.Wide.Width, row.Group.ExtraWide.Width)));

    [Fact]
    public void LineWidthSteppingAndNearestMatchFollowTheIso128RootTwoProgression() {
        Assert.True(LineWidth.Width025 < LineWidth.Width050);
        Assert.Equal(Some(LineWidth.Width050), LineWidth.Width025.Shift(2));
        Assert.True(LineWidth.Width013.Shift(-1).IsNone);
        Assert.True(LineWidth.Width200.Shift(1).IsNone);
        Assert.Equal(Some(LineWidth.Width035), LineWidth.Nearest(UnitsNet.Length.FromMillimeters(0.36m)));
        Assert.True(LineWidth.Nearest(UnitsNet.Length.Zero).IsNone);
        Assert.Equal(Some(LineGroup.Group050), LineGroup.Nearest(UnitsNet.Length.FromMillimeters(0.52m)));
    }

    [Fact]
    public void ParallelLinesKeepSevenTenthsOfAMillimeterOrTwiceTheirWidthApart() {
        Assert.Equal(UnitsNet.Length.FromMillimeters(0.7m), LineWidth.Width025.MinimumGap);
        Assert.Equal(UnitsNet.Length.FromMillimeters(1.4m), LineWidth.Width070.MinimumGap);
        Assert.Equal(UnitsNet.Length.FromMillimeters(0.7m), LineGroup.Group050.Hatching(UnitsNet.Length.FromMillimeters(1)).Pitch);
    }

    [Fact]
    public void EachPracticePlotsItsLinesAtTheWidthsItPublishes()
        => Assert.All(Seq<(SheetSize Size, LineRole Role, decimal Millimeters)>(
            (SheetSize.A3, LineRole.Outline, 0.5m), (SheetSize.A1, LineRole.Outline, 0.7m),
            (SheetSize.AnsiD, LineRole.Outline, 0.6m), (SheetSize.AnsiD, LineRole.Hidden, 0.3m),
            (SheetSize.ArchD, LineRole.Hatching, 0.18m), (SheetSize.ArchD, LineRole.Dimension, 0.25m),
            (SheetSize.ArchD, LineRole.Outline, 0.35m), (SheetSize.ArchD, LineRole.Cut, 0.5m), (SheetSize.ArchD, LineRole.Border, 0.7m)), static row =>
            Assert.Equal(UnitsNet.Length.FromMillimeters(row.Millimeters), new Sheet(row.Size, SheetOrientation.Landscape).Lines.Stroke(row.Role).Width.Width));
}
