using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ScalesTests {

    // --- [RATIOS]

    [Theory]
    [InlineData(0d)]
    [InlineData(-1d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void ADetailCannotUseANonpositiveOrNonfiniteScale(double ratio)
        => Assert.Equal(ratio, DrawingScale.Validated(ratio).RequireFailure().Single<DraftingReason.ScaleRatio>().Ratio.ToDouble());

    [Theory]
    [InlineData("0:50")]
    [InlineData("1:0")]
    [InlineData("-1:-50")]
    [InlineData("1:2:3")]
    [InlineData("1:2.5")]
    public void AScaleRequiresTwoUnsignedNonzeroWholeTerms(string text)
        => Assert.All(DrawingScale.Parse(text).RequireFailure().Failures<DraftingReason.ScaleTerms>(), fault => Assert.Equal(text, fault.Text));

    [Fact]
    public void MultiplyingBothTermsLeavesThePaperAndModelDistancesInTheSameProportion()
        => Gen.Int[1, 500].Select(Gen.Int[1, 500], Gen.Int[2, 10_000]).Sample(static (paper, model, multiple) => {
            DrawingScale scale = DrawingScale.Parse(string.Create(CultureInfo.InvariantCulture, $"{paper * multiple}:{model * multiple}")).ThrowIfFail();
            UnitsNet.Length unitLength = UnitsNet.Length.FromInches(1);

            Assert.Equal(unitLength * paper, scale.ToPaper(unitLength * model));
            Assert.Equal(unitLength * model, scale.ToModel(unitLength * paper));
            Assert.Equal(BigInteger.One, BigInteger.GreatestCommonDivisor(scale.Terms.Paper, scale.Terms.Model));
        });

    // --- [NOTATION]

    [Fact]
    public void RemovingTheSpaceInAMixedInchFractionMustNotSelectTheSameScale() {
        Assert.Equal(Some(UnitsNet.Length.FromFeet(1)), ScaleSeries.Architectural.Read("1 1/2\"=1'-0\"").Map(static scale => scale.ToModel(UnitsNet.Length.FromInches(1.5m))));
        Assert.True(ScaleSeries.Architectural.Read("11/2\"=1'-0\"").IsNone);
    }

    // --- [TOLERANCE]

    [Theory]
    [InlineData(0.72, 0.45, "1:1")]
    [InlineData(0.69, 0.45, "1:2")]
    [InlineData(0.89, 0.12, null)]
    [InlineData(1.125, 0.12, null)]
    [InlineData(1, double.PositiveInfinity, null)]
    public void ScaleSelectionUsesTheSmallerEnlargementFactorInEitherDirection(double ratio, double tolerance, string? expected)
        => Assert.Equal(Optional(expected), ScaleSeries.Iso5455.Nearest(ratio, tolerance).Map(static scale => scale.ToString()));
}
