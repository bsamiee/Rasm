using Rasm.Drafting.Sheets;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Scales;
using UnitsNet;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LinesTests {

    // --- [WIDTHS]

    [Fact]
    public void RoundEndsLeaveTwelveWidthsOfInkAndThreeOfDaylightOnHiddenLines()
        => Assert.All(LineWidth.Items, static pen => {
            Seq<UnitsNet.Length> pattern = toSeq(LineRole.Hidden.Type.Pattern(pen, LineCap.Round));

            Assert.Collection(pattern,
                stroke => Assert.Equal(pen.Width * 12, stroke + pen.Width),
                gap => Assert.Equal(pen.Width * 3, -gap - pen.Width));
        });

    [Fact]
    public void APointShorterThanThePenBecomesASingleCapInsteadOfAGap() => Assert.Equal(UnitsNet.Length.Zero, toSeq(LineType.Dotted.Pattern(LineWidth.Width035, LineCap.Round))[0]);

    [Fact]
    public void EachIso128LineGroupPairsItsWideLineWithTheNarrowAndExtraWideWidthsOfTheStandard()
        => Assert.All(Seq<(LineGroup Group, decimal Narrow, decimal Wide, decimal ExtraWide)>(
            (LineGroup.Group025, 0.13m, 0.25m, 0.5m), (LineGroup.Group035, 0.18m, 0.35m, 0.7m), (LineGroup.Group050, 0.25m, 0.5m, 1m),
            (LineGroup.Group070, 0.35m, 0.7m, 1.4m), (LineGroup.Group100, 0.5m, 1m, 2m)), static row =>
            Assert.Equal(
                (UnitsNet.Length.FromMillimeters(row.Narrow), UnitsNet.Length.FromMillimeters(row.Wide), UnitsNet.Length.FromMillimeters(row.ExtraWide)),
                (row.Group.Width(LineWeight.Narrow).Width, row.Group.Width(LineWeight.Wide).Width, row.Group.Width(LineWeight.ExtraWide).Width)));

    [Fact]
    public void LineWidthSteppingAndNearestMatchFollowTheIso128RootTwoProgression() {
        Assert.True(LineWidth.Width025 < LineWidth.Width050);
        Assert.Equal(Some(LineWidth.Width050), LineWidth.Width025.Shift(2));
        Assert.True(LineWidth.Width013.Shift(-1).IsNone);
        Assert.True(LineWidth.Width200.Shift(1).IsNone);
        Assert.Equal(UnitsNet.Length.FromMillimeters(0.7m), LineWidth.Width025.MinimumGap);
        Assert.Equal(UnitsNet.Length.FromMillimeters(1.4m), LineWidth.Width070.MinimumGap);
        Assert.Equal(Some(LineWidth.Width035), LineWidth.Nearest(UnitsNet.Length.FromMillimeters(0.36m)));
        Assert.True(LineWidth.Nearest(UnitsNet.Length.Zero).IsNone);
        Assert.Equal(LineGroup.Group050, LineGroup.ForSheet(SheetSize.Standard.A3));
        Assert.Equal(LineGroup.Group070, LineGroup.ForSheet(SheetSize.Standard.A1));
        Assert.Equal(Some(LineGroup.Group050), LineGroup.Nearest(UnitsNet.Length.FromMillimeters(0.52m)));
    }

    // --- [PATTERNS]

    [Fact]
    public void StrokePeriodAndSymmetricSpanFitPlaceDashesAtBothEndsOfNonContinuousLines() {
        StrokeStyle hidden = LineGroup.Group050.Stroke(LineRole.Hidden);
        StrokeStyle center = LineGroup.Group050.Stroke(LineRole.Center);
        StrokeStyle outline = LineGroup.Group050.Stroke(LineRole.Outline);

        Assert.Equal(UnitsNet.Length.FromMillimeters(3.75m), hidden.Period);
        Assert.Equal(UnitsNet.Length.Zero, outline.Period);
        Assert.True(outline.FitScale(UnitsNet.Length.FromMillimeters(50)).IsNone);
        Assert.True(hidden.FitScale(UnitsNet.Length.Zero).IsNone);
        Assert.Equal(Some(QuantityValue.One), hidden.FitScale(hidden.Period * 3 + hidden.Pattern.Head));
        Assert.Equal(
            toSeq(hidden.Pattern).Map(static seg => seg * 50),
            toSeq(hidden.PatternAt(DrawingScale.FromTerms(1, 50).ThrowIfFail())));
        Assert.Equal(LineType.LongDashedDotted, center.Type);
        Assert.Equal(LineGroup.Group050.Stroke(LineRole.Hatching).Width.MinimumGap, LineGroup.Group050.HatchingFor(UnitsNet.Length.FromMillimeters(1)).Spacing);
    }
}
