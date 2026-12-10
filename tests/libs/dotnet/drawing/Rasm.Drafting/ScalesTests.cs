using System.Numerics;
using CsCheck;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ScalesTests {

    // --- [VALIDATION_AND_PARSING]

    [Theory]
    [InlineData(0d)]
    [InlineData(-0.5d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.NegativeInfinity)]
    public void DrawingScaleValidatedRejectsNonPositiveAndNonFiniteRatios(double ratio) =>
        Expect.FailedReason(DrawingScale.Validated(ratio), DraftingReason.ScaleRatio);

    [Theory]
    [InlineData("")]
    [InlineData("1")]
    [InlineData("1:0")]
    [InlineData("0:1")]
    [InlineData("-1:50")]
    [InlineData("1:-50")]
    [InlineData("1:2:3")]
    [InlineData("1:abc")]
    [InlineData(" 1:50")]
    [InlineData("1:50 ")]
    public void DrawingScaleParseRejectsMalformedStrings(string text) =>
        Expect.FailedReason(DrawingScale.Parse(text), DraftingReason.ScaleRatio);

    [Fact]
    public void DrawingScaleReducesRationalTermsAndInvertsPaperAndModelExactly() {
        DrawingScale reduced = DrawingScale.Parse("4:200").ThrowIfFail();
        Assert.Equal((new BigInteger(1), new BigInteger(50)), reduced.Terms);
        Assert.Equal("1:50", reduced.ToString());

        DrawingScale enlarging = DrawingScale.Parse("10:2").ThrowIfFail();
        Assert.Equal((new BigInteger(5), new BigInteger(1)), enlarging.Terms);
        Assert.Equal("5:1", enlarging.ToString());

        Gen.Int[1, 500].Select(Gen.Int[1, 500], Gen.Int[1, 10_000]).Sample(static (paper, model, mm) => {
            DrawingScale scale = DrawingScale.Validated(QuantityValue.FromTerms(paper, model)).ThrowIfFail();
            Length modelLen = Length.FromMillimeters(mm);
            Assert.Equal(modelLen, scale.ToModel(scale.ToPaper(modelLen)));
            Assert.Equal(modelLen, scale.ToPaper(scale.ToModel(modelLen)));
        });
    }

    // --- [SERIES]

    [Fact]
    public void StandardSeriesContainDocumentedCountsAndRoundTripNotations() {
        Assert.Equal(18, ScaleSeries.Iso5455.Members.Count);
        Assert.Equal(16, ScaleSeries.Architectural.Members.Count);
        Assert.Equal(6, ScaleSeries.Engineering.Members.Count);

        foreach (ScaleSeries series in Seq(ScaleSeries.Iso5455, ScaleSeries.Architectural, ScaleSeries.Engineering)) {
            foreach (DrawingScale member in series.Members) {
                string notation = series.Notation(member).IfNone(static () => throw new InvalidOperationException("missing notation"));
                Assert.Equal(Some(member), series.Read($"  {notation.ToUpperInvariant()}  "));
            }
        }

        Assert.True(ScaleSeries.Iso5455.Read("1:3").IsNone);
        Assert.Equal(Some(DrawingScale.Parse("1:50").ThrowIfFail()), ScaleSeries.Iso5455.Read("1:50"));
        DrawingScale quarterInchPerFoot = DrawingScale.Parse("1:48").ThrowIfFail();
        DrawingScale oneInchPerTwentyFeet = DrawingScale.Parse("1:240").ThrowIfFail();
        Assert.Contains(quarterInchPerFoot, ScaleSeries.Architectural.Members);
        Assert.Contains(oneInchPerTwentyFeet, ScaleSeries.Engineering.Members);
        string archNotation = ScaleSeries.Architectural.Notation(quarterInchPerFoot).IfNone(static () => throw new InvalidOperationException("missing 1:48 architectural notation"));
        string engNotation = ScaleSeries.Engineering.Notation(oneInchPerTwentyFeet).IfNone(static () => throw new InvalidOperationException("missing 1:240 engineering notation"));
        Assert.Contains("1/4", archNotation, StringComparison.Ordinal);
        Assert.Contains("20'", engNotation, StringComparison.Ordinal);
        Assert.Equal(Some(quarterInchPerFoot), ScaleSeries.Architectural.Read(archNotation));
        Assert.Equal(Some(oneInchPerTwentyFeet), ScaleSeries.Engineering.Read(engNotation));
    }

    [Fact]
    public void ScaleSeriesValidatedRejectsEmptyAndDeduplicatesMembers() {
        Expect.FailedReason(ScaleSeries.Validated([], static s => Some(s.ToString())), DraftingReason.Repeated);
        DrawingScale oneToTen = DrawingScale.Parse("1:10").ThrowIfFail();
        DrawingScale oneToTwenty = DrawingScale.Parse("1:20").ThrowIfFail();
        ScaleSeries series = ScaleSeries.Validated([oneToTen, oneToTen, oneToTwenty], static s => Some(s.ToString())).ThrowIfFail();
        Assert.Equal(2, series.Members.Count);
    }

    // --- [NEAREST]

    [Fact]
    public void NearestRespectsLogSpaceToleranceEdge() {
        DrawingScale oneToFifty = DrawingScale.Parse("1:50").ThrowIfFail();
        Assert.Equal(Some(oneToFifty), ScaleSeries.Iso5455.Nearest(0.02d, 0d));
        Assert.Equal(Some(oneToFifty), ScaleSeries.Iso5455.Nearest(0.02d * 1.09d, 0.1d));
        Assert.True(ScaleSeries.Iso5455.Nearest(0.02d * 1.11d, 0.1d).IsNone);
        Assert.Equal(Some(oneToFifty), ScaleSeries.Iso5455.Nearest(0.02d / 1.09d, 0.1d));
    }

    [Theory]
    [InlineData(0d, double.PositiveInfinity)]
    [InlineData(double.PositiveInfinity, double.PositiveInfinity)]
    [InlineData(0d, 0.5d)]
    [InlineData(-0.02d, 0.5d)]
    [InlineData(double.NaN, 0.5d)]
    [InlineData(double.NegativeInfinity, 0.5d)]
    [InlineData(0.02d, -0.01d)]
    [InlineData(0.02d, double.NaN)]
    [InlineData(0.02d, double.PositiveInfinity)]
    public void NearestReturnsNoneForInvalidRatioOrTolerance(double ratio, double tolerance) =>
        Assert.True(ScaleSeries.Iso5455.Nearest(ratio, tolerance).IsNone);
}
