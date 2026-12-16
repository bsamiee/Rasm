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
    public void APointShorterThanThePenBecomesASingleCapInsteadOfAGap()
        => Assert.Equal(UnitsNet.Length.Zero, toSeq(LineType.Dotted.Pattern(LineWidth.Width035, LineCap.Round))[0]);
}
