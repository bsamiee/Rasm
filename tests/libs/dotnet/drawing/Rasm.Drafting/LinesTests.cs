using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LinesTests {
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
}
