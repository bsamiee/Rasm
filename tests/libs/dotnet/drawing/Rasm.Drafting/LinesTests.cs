using UnitsNet;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LinesTests {

    // --- [WIDTHS_AND_GROUPS]

    [Fact]
    public void LineWidthTableMatchesIso128Progression() {
        decimal[] expectedMillimeters = [0.13m, 0.18m, 0.25m, 0.35m, 0.5m, 0.7m, 1m, 1.4m, 2m];
        Assert.Equal(expectedMillimeters.Length, LineWidth.Items.Count);
        for (int index = 0; index < expectedMillimeters.Length; index++)
            Assert.Equal(Length.FromMillimeters(expectedMillimeters[index]), LineWidth.Items[index].Width);
    }

    public static TheoryData<string, decimal, decimal, decimal, decimal, decimal> GroupRows { get; } = new() {
        { "025", 0.13m, 0.18m, 0.25m, 0.5m, 1.3m },
        { "035", 0.18m, 0.25m, 0.35m, 0.7m, 1.8m },
        { "050", 0.25m, 0.35m, 0.5m, 1m, 2.5m },
        { "070", 0.35m, 0.5m, 0.7m, 1.4m, 3.5m },
        { "100", 0.5m, 0.7m, 1m, 2m, 5m },
    };

    [Theory]
    [MemberData(nameof(GroupRows))]
    public void LineGroupResolvesAllFourWeightsAndHatchingGeometry(string code, decimal narrow, decimal medium, decimal wide, decimal extraWide, decimal hatchSpacing) {
        LineGroup group = code switch {
            "025" => LineGroup.Group025,
            "035" => LineGroup.Group035,
            "050" => LineGroup.Group050,
            "070" => LineGroup.Group070,
            _ => LineGroup.Group100,
        };
        Assert.Equal(Length.FromMillimeters(narrow), group.Width(LineWeight.Narrow).Width);
        Assert.Equal(Length.FromMillimeters(medium), group.Width(LineWeight.Medium).Width);
        Assert.Equal(Length.FromMillimeters(wide), group.Width(LineWeight.Wide).Width);
        Assert.Equal(Length.FromMillimeters(extraWide), group.Width(LineWeight.ExtraWide).Width);
        Assert.Equal((Angle.FromDegrees(45), Length.FromMillimeters(hatchSpacing)), group.Hatching);
    }

    // --- [PATTERNS_AND_CAPS]

    public static TheoryData<string, decimal[]> Iso128Patterns { get; } = new() {
        { "01", [12m] },
        { "02", [12m, -3m] },
        { "03", [12m, -18m] },
        { "04", [24m, -3m, 0.5m, -3m] },
        { "05", [24m, -3m, 0.5m, -3m, 0.5m, -3m] },
        { "06", [24m, -3m, 0.5m, -3m, 0.5m, -3m, 0.5m, -3m] },
        { "07", [0.5m, -3m] },
        { "08", [24m, -3m, 6m, -3m] },
        { "09", [24m, -3m, 6m, -3m, 6m, -3m] },
        { "10", [12m, -3m, 0.5m, -3m] },
        { "11", [12m, -3m, 12m, -3m, 0.5m, -3m] },
        { "12", [12m, -3m, 0.5m, -3m, 0.5m, -3m] },
        { "13", [12m, -3m, 12m, -3m, 0.5m, -3m, 0.5m, -3m] },
        { "14", [12m, -3m, 0.5m, -3m, 0.5m, -3m, 0.5m, -3m] },
        { "15", [12m, -3m, 12m, -3m, 0.5m, -3m, 0.5m, -3m, 0.5m, -3m] },
    };

    [Theory]
    [MemberData(nameof(Iso128Patterns))]
    public void LineTypePatternsMatchIso128TableUnderButtAndRoundCaps(string code, decimal[] expectedMultiples) {
        Assert.Equal(15, LineType.Items.Count);
        LineType lineType = LineType.Get(code);
        LineWidth width = LineWidth.Width050;

        Seq<Length> butt = toSeq(lineType.Pattern(width, LineCap.Butt)).Strict();
        Seq<Length> round = toSeq(lineType.Pattern(width, LineCap.Round)).Strict();
        Assert.Equal(expectedMultiples.Length, butt.Count);
        Assert.Equal(expectedMultiples.Length, round.Count);

        for (int index = 0; index < expectedMultiples.Length; index++) {
            decimal m = expectedMultiples[index];
            Assert.Equal(Length.FromMillimeters(0.5m * m), butt[index]);
            decimal expectedRound = m is > 0m and <= 1m ? 0m : m - 1m;
            Assert.Equal(Length.FromMillimeters(0.5m * expectedRound), round[index]);
        }
    }

    [Fact]
    public void RoundCapConservesDashGapPeriodWhenAllStrokesExceedLineWidth() {
        foreach (LineType lineType in Seq(LineType.Dashed, LineType.DashedSpaced, LineType.LongDashedShortDashed, LineType.LongDashedDoubleShortDashed)) {
            Length buttPeriod = toSeq(lineType.Pattern(LineWidth.Width035, LineCap.Butt)).Fold(Length.Zero, static (sum, seg) => sum + seg.Abs());
            Length roundPeriod = toSeq(lineType.Pattern(LineWidth.Width035, LineCap.Round)).Fold(Length.Zero, static (sum, seg) => sum + seg.Abs());
            Assert.Equal(buttPeriod, roundPeriod);
        }
    }

    [Fact]
    public void LineRolesBindExpectedIsoTypesAndWeights() {
        Assert.Equal((LineType.Continuous, LineWeight.Wide), (LineRole.Outline.Type, LineRole.Outline.Weight));
        Assert.Equal((LineType.Dashed, LineWeight.Narrow), (LineRole.Hidden.Type, LineRole.Hidden.Weight));
        Assert.Equal((LineType.Continuous, LineWeight.ExtraWide), (LineRole.Cut.Type, LineRole.Cut.Weight));
        Assert.Equal((LineType.Continuous, LineWeight.Narrow), (LineRole.Tangent.Type, LineRole.Tangent.Weight));
        Assert.Equal((LineType.Continuous, LineWeight.Narrow), (LineRole.Hatching.Type, LineRole.Hatching.Weight));
    }
}
