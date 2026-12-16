using System.Globalization;
using CsCheck;
using Rasm.Testing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.UI.Tests.Editing.Values;

public sealed class ValuesTests {
    [Theory]
    [InlineData(-float.Epsilon)]
    [InlineData(1.00000012f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity)]
    public void ACheckedFractionRejectsEverySideOfItsClosedInterval(float value)
        => Expect.FailedReason(Fraction.Validated(value), UIReason.Range);

    [Theory]
    [InlineData(-5f, 0f)]
    [InlineData(5f, 1f)]
    public void ExtrapolatedFractionsStopAtTheReachedEndpoint(float progress, float endpoint) {
        Fraction from = Fraction.Clamped(0.25f);
        Fraction to = Fraction.Clamped(0.75f);

        Assert.Equal(Some(endpoint), from.Toward(to, progress).Map(static held => (float)held));
    }

    [Fact]
    public void APartitionSpansTheWholeRangeInEqualIntervals()
        => Gen.Int[2, 1025].Sample(static count => {
            Seq<float> points = Fraction.Partition(count).Map(static point => (float)point);

            Assert.Equal(count, points.Count);
            Assert.Equal(0f, points[0]);
            Assert.Equal(1f, points[count - 1]);
            Assert.All(points.Zip(points.Tail), step => Assert.Equal(1f / (count - 1), step.Item2 - step.Item1, 1.5e-7f));
        });

    [Theory]
    [InlineData(0f)]
    [InlineData(-float.Epsilon)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity)]
    public void ACheckedFactorRefusesZeroNegativeAndNonfiniteInputs(float value)
        => Expect.FailedReason(Factor.Validated(value), UIReason.Range);

    [Theory]
    [InlineData(1.5d, "↑1,5")]
    [InlineData(0d, "0,0")]
    [InlineData(-1.5d, "-1,5")]
    public void AReadoutUsesTheHostsSignsAndLeavesZeroUnsigned(double value, string expected) {
        CultureInfo culture = new("de-DE") { NumberFormat = { PositiveSign = "↑", NegativeSign = "-" } };
        Assert.Equal(expected, new QuantityFormat(culture).Write(new Dimension.Number(1) { Signed = true }, value), StringComparer.Ordinal);
    }

    public static TheoryData<float, Unicolour> BandEdges => new() {
        { 0f, Css.Blue },
        { float.BitDecrement(0.5f), Css.Blue },
        { 0.5f, Css.Green },
        { 1f, Css.Green },
    };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(BandEdges))]
    public void BandsUseMidpointColorsAndSwitchAtTheStartOfTheNewBand(float at, Unicolour expected) {
        ColorRamp ramp = new ColorRamp.Stepped([
            new Stop(new ColorValue.Fixed(Css.Red), Fraction.MinValue),
            new Stop(new ColorValue.Fixed(Css.Blue), Fraction.Clamped(0.2f)),
            new Stop(new ColorValue.Fixed(Css.Green), Fraction.Clamped(0.65f)),
        ]);

        Assert.Equal(Some<ColorValue>(new ColorValue.Fixed(expected)), ramp.Banded(2).At(Fraction.Clamped(at)));
    }
}
