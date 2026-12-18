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
    public void ADetailCannotUseANonpositiveOrNonfiniteScale(double ratio) => Assert.Equal(ratio, DrawingScale.Validated(ratio).RequireFailure().Single<DraftingReason.ScaleRatio>().Ratio.ToDouble());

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

    [Fact]
    public void ScaleAlgebraPreservesAreaQuadraticallyAndFormsAGroupUnderComposition() {
        DrawingScale oneToFifty = DrawingScale.FromTerms(1, 50).ThrowIfFail();
        DrawingScale doubleSize = DrawingScale.FromTerms(2, 1).ThrowIfFail();

        Assert.True(DrawingScale.Full.IsFull);
        Assert.True(oneToFifty.IsReduction);
        Assert.True(doubleSize.IsEnlargement);
        Assert.Equal(50d, oneToFifty.ModelPerPaper);
        Assert.Equal(DrawingScale.Full, oneToFifty.Compose(oneToFifty.Inverse()));
        Assert.Equal(DrawingScale.FromTerms(1, 25).ThrowIfFail(), oneToFifty.Compose(doubleSize));
        Assert.Equal(DrawingScale.FromTerms(1, 100).ThrowIfFail(), oneToFifty.RelativeTo(doubleSize));
        Assert.Equal(UnitsNet.Area.FromSquareMeters(2500), oneToFifty.ToModel(UnitsNet.Area.FromSquareMeters(1)));
        Assert.Equal(UnitsNet.Area.FromSquareMeters(1), oneToFifty.ToPaper(UnitsNet.Area.FromSquareMeters(2500)));
    }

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
    public void ScaleSelectionUsesTheSmallerEnlargementFactorInEitherDirection(double ratio, double tolerance, string? expected)
        => Assert.Equal(Optional(expected), ScaleSeries.Iso5455.Nearest(ratio, tolerance).Map(static scale => scale.ToString()));

    [Fact]
    public void ScaleSeriesSupportsStructuralEqualityBoundsCeilingFittingAndCombination() {
        DrawingScale oneToFifty = DrawingScale.FromTerms(1, 50).ThrowIfFail();
        DrawingScale oneToHundred = DrawingScale.FromTerms(1, 100).ThrowIfFail();
        ScaleSeries first = ScaleSeries.Validated([oneToHundred, oneToFifty, oneToFifty], static scale => Some(scale.ToString())).ThrowIfFail();
        ScaleSeries second = ScaleSeries.Validated([oneToFifty, oneToHundred], static scale => Some(scale.ToString())).ThrowIfFail();
        ScaleSeries combined = ScaleSeries.Architectural.Combine(ScaleSeries.Engineering);

        Assert.Equal(first, second);
        Assert.Equal(first.GetHashCode(), second.GetHashCode());
        Assert.Equal((oneToHundred, oneToFifty), (first.Smallest, first.Largest));
        Assert.Equal(Some(oneToFifty), ScaleSeries.Iso5455.Ceiling(DrawingScale.FromTerms(1, 75).ThrowIfFail()));
        Assert.Equal(Some(oneToFifty), ScaleSeries.Iso5455.Fit(UnitsNet.Length.FromMillimeters(200), UnitsNet.Length.FromMeters(10)));
        Assert.Equal(Some(oneToHundred), ScaleSeries.Iso5455.Fit(
            (UnitsNet.Length.FromMillimeters(400), UnitsNet.Length.FromMillimeters(200)),
            (UnitsNet.Length.FromMeters(10), UnitsNet.Length.FromMeters(15))));
        Assert.True(ScaleSeries.Iso5455.Nearest(double.NaN, 0.1d).IsNone);
        Assert.True(ScaleSeries.Iso5455.Nearest(0.02d, -0.1d).IsNone);
        Assert.True(combined.Read("1/4\" = 1'-0\"").IsSome);
        Assert.True(combined.Read("1\" = 20'-0\"").IsSome);
    }
}
