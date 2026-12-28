using Rasm.Drafting.Scales;
using System.Globalization;
using System.Numerics;
using UnitsNet.Units;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ScalesTests {

    // --- [RATIOS]

    [Theory]
    [InlineData(0d)]
    [InlineData(-1d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void ADetailCannotUseANonpositiveOrNonfiniteScale(double ratio) => _ = Expect.FailedReason(DrawingScale.Validated(ratio), DraftingReason.Range);

    [Theory]
    [InlineData("0:50")]
    [InlineData("1:0")]
    [InlineData("-1:-50")]
    [InlineData("1:2:3")]
    [InlineData("1:2.5")]
    public void AScaleRequiresTwoUnsignedNonzeroWholeTerms(string text)
        => Assert.Equal(Some(text), Expect.FailedReason(DrawingScale.Parse(text), DraftingReason.Unreadable).SubjectAs<string>());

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

        Assert.Equal(DrawingScale.Full, oneToFifty.Compose(oneToFifty.Inverse()));
        Assert.Equal(DrawingScale.FromTerms(1, 25).ThrowIfFail(), oneToFifty.Compose(doubleSize));
        Assert.Equal(DrawingScale.FromTerms(1, 100).ThrowIfFail(), oneToFifty.RelativeTo(doubleSize));
        Assert.Equal(UnitsNet.Area.FromSquareMeters(2500), oneToFifty.ToModel(UnitsNet.Area.FromSquareMeters(1)));
        Assert.Equal(UnitsNet.Area.FromSquareMeters(1), oneToFifty.ToPaper(UnitsNet.Area.FromSquareMeters(2500)));
    }

    [Fact]
    public void RemovingTheSpaceInAMixedInchFractionMustNotSelectTheSameScale() {
        Assert.Equal(Some(UnitsNet.Length.FromFeet(1)), ScaleSeries.Architectural.Read("1 1/2\"=1'-0\"").Map(static scale => scale.ToModel(UnitsNet.Length.FromInches(1.5m))));
        Assert.True(ScaleSeries.Architectural.Read("11/2\"=1'-0\"").IsNone);
    }

    [Theory]
    [InlineData("1/4\" = 1'-0\"", 1, 48)]
    [InlineData("3/32\"=1'-0\"", 1, 128)]
    [InlineData("1 1/2\" = 1'", 1, 8)]
    [InlineData("1\" = 40'", 1, 480)]
    public void AnImperialScaleReadsAsTheRatioOfItsTwoLengths(string text, int paper, int model)
        => Assert.Equal(DrawingScale.FromTerms(paper, model).ThrowIfFail(), DrawingScale.Parse(text).ThrowIfFail());

    [Fact]
    public void AScaleBarCountsInOnesTwosAndFives() {
        ScaleBar bar = ScaleBar.Fitting(DrawingScale.FromTerms(1, 50).ThrowIfFail(), UnitsNet.Length.FromMillimeters(120), LengthUnit.Meter).ThrowIfFail();

        Assert.Equal((UnitsNet.Length.FromMeters(1), 5, UnitsNet.Length.FromMillimeters(100)), (bar.Division, bar.Count, bar.PaperLength));
    }

    // --- [SELECTION]

    [Theory]
    [InlineData(0.72, 0.45, "1:1")]
    [InlineData(0.69, 0.45, "1:2")]
    [InlineData(0.89, 0.12, null)]
    [InlineData(1.125, 0.12, null)]
    public void ScaleSelectionUsesTheSmallerEnlargementFactorInEitherDirection(double ratio, double tolerance, string? expected)
        => Assert.Equal(Optional(expected), DrawingScale.Observed(ratio).ToOption().Bind(target => ScaleSeries.Iso5455.Nearest(target, tolerance)).Map(static scale => scale.ToString()));

    [Fact]
    public void ScaleSeriesFitsBothDimensionsUsingTheFinestFeasibleScale() {
        DrawingScale oneToFifty = DrawingScale.FromTerms(1, 50).ThrowIfFail();
        DrawingScale oneToHundred = DrawingScale.FromTerms(1, 100).ThrowIfFail();

        Assert.Equal(Some(oneToFifty), ScaleSeries.Iso5455.Fit(UnitsNet.Length.FromMillimeters(200), UnitsNet.Length.FromMeters(10)));
        Assert.Equal(Some(oneToHundred), ScaleSeries.Iso5455.Fit(
            (UnitsNet.Length.FromMillimeters(400), UnitsNet.Length.FromMillimeters(200)),
            (UnitsNet.Length.FromMeters(10), UnitsNet.Length.FromMeters(15))));
    }
}
