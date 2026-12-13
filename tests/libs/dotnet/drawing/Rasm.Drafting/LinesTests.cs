using UnitsNet;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LinesTests {

    // --- [GROUPS]

    [Fact]
    public void LineGroupResolvesAllFourWeightsAndHatchingGeometry()
        => Assert.All(Seq<(LineGroup Group, decimal Narrow, decimal Medium, decimal Wide, decimal ExtraWide, decimal HatchSpacing)>(
            (LineGroup.Group025, 0.13m, 0.18m, 0.25m, 0.5m, 1.3m),
            (LineGroup.Group035, 0.18m, 0.25m, 0.35m, 0.7m, 1.8m),
            (LineGroup.Group050, 0.25m, 0.35m, 0.5m, 1m, 2.5m),
            (LineGroup.Group070, 0.35m, 0.5m, 0.7m, 1.4m, 3.5m),
            (LineGroup.Group100, 0.5m, 0.7m, 1m, 2m, 5m)),
            static row => {
                Assert.Equal(UnitsNet.Length.FromMillimeters(row.Narrow), row.Group.Width(LineWeight.Narrow).Width);
                Assert.Equal(UnitsNet.Length.FromMillimeters(row.Medium), row.Group.Width(LineWeight.Medium).Width);
                Assert.Equal(UnitsNet.Length.FromMillimeters(row.Wide), row.Group.Width(LineWeight.Wide).Width);
                Assert.Equal(UnitsNet.Length.FromMillimeters(row.ExtraWide), row.Group.Width(LineWeight.ExtraWide).Width);
                Assert.Equal((Angle.FromDegrees(45), UnitsNet.Length.FromMillimeters(row.HatchSpacing)), row.Group.Hatching);
            });

    // --- [PATTERNS_AND_CAPS]

    [Fact]
    public void LineTypePatternsScaleByWidthAndAdjustForButtAndRoundCaps()
        => Assert.All(Seq<(LineType Type, Seq<decimal> ButtMm, Seq<decimal> RoundMm)>(
            (LineType.Continuous, [6m], [5.5m]),
            (LineType.Dashed, [6m, -1.5m], [5.5m, -2m]),
            (LineType.Dotted, [0.25m, -1.5m], [0m, -2m]),
            (LineType.LongDashedDotted, [12m, -1.5m, 0.25m, -1.5m], [11.5m, -2m, 0m, -2m])),
            static row => {
                Assert.Equal(row.ButtMm.Map(static mm => UnitsNet.Length.FromMillimeters(mm)), toSeq(row.Type.Pattern(LineWidth.Width050, LineCap.Butt)));
                Assert.Equal(row.RoundMm.Map(static mm => UnitsNet.Length.FromMillimeters(mm)), toSeq(row.Type.Pattern(LineWidth.Width050, LineCap.Round)));
            });

    [Fact]
    public void RoundCapConservesDashGapPeriodWhenAllStrokesExceedLineWidth()
        => Assert.All(Seq(LineType.Dashed, LineType.DashedSpaced, LineType.LongDashedShortDashed, LineType.LongDashedDoubleShortDashed), static lineType => {
            UnitsNet.Length buttPeriod = toSeq(lineType.Pattern(LineWidth.Width035, LineCap.Butt)).Fold(UnitsNet.Length.Zero, static (sum, seg) => sum + seg.Abs());
            UnitsNet.Length roundPeriod = toSeq(lineType.Pattern(LineWidth.Width035, LineCap.Round)).Fold(UnitsNet.Length.Zero, static (sum, seg) => sum + seg.Abs());
            Assert.Equal(buttPeriod, roundPeriod);
        });
}
