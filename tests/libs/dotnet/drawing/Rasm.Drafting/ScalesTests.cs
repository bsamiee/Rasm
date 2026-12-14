using System.Numerics;
using CsCheck;
using Rasm.Testing;
using UnitsNet;
using Xunit;
using Xunit.Sdk;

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
    public void DrawingScaleValidatedRejectsNonPositiveAndNonFiniteRatios(double ratio)
        => Expect.FailedReason(DrawingScale.Validated(ratio), DraftingReason.ScaleRatio);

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
    public void DrawingScaleParseRejectsMalformedStrings(string text)
        => Expect.FailedReason(DrawingScale.Parse(text), DraftingReason.ScaleRatio);

    [Fact]
    public void DrawingScaleReducesRationalTermsAndInvertsPaperAndModelExactly() {
        DrawingScale reduced = DrawingScale.Parse("4:200").ThrowIfFail();
        Assert.Equal((new BigInteger(1), new BigInteger(50)), reduced.Terms);
        Assert.Equal("1:50", reduced.ToString());
        Assert.Equal(UnitsNet.Length.FromMillimeters(25), reduced.ToPaper(UnitsNet.Length.FromMillimeters(1250)));
        Assert.Equal(UnitsNet.Length.FromMillimeters(150), reduced.ToModel(UnitsNet.Length.FromMillimeters(3)));

        DrawingScale enlarging = DrawingScale.Parse("10:2").ThrowIfFail();
        Assert.Equal((new BigInteger(5), new BigInteger(1)), enlarging.Terms);
        Assert.Equal("5:1", enlarging.ToString());

        Gen.Int[1, 500].Select(Gen.Int[1, 500], Gen.Int[1, 10_000]).Sample(static (paper, model, mm) => {
            DrawingScale scale = DrawingScale.Validated(QuantityValue.FromTerms(paper, model)).ThrowIfFail();
            UnitsNet.Length modelLen = UnitsNet.Length.FromMillimeters(mm);
            Assert.Equal(modelLen, scale.ToModel(scale.ToPaper(modelLen)));
            Assert.Equal(modelLen, scale.ToPaper(scale.ToModel(modelLen)));
        });
    }

    // --- [SERIES]

    [Fact]
    public void StandardSeriesRoundTripNotationsCaseInsensitivelyAndRejectAbsentScales() {
        Assert.All(
            from series in Seq(ScaleSeries.Iso5455, ScaleSeries.Architectural, ScaleSeries.Engineering)
            from member in series.Members
            select (Series: series, Member: member),
            static pair => {
                string notation = pair.Series.Notation(pair.Member).IfNone(static () => throw FailException.ForFailure("missing notation"));
                Assert.Equal(Some(pair.Member), pair.Series.Read($"  {notation.ToUpperInvariant()}  "));
                Assert.Equal(Some(pair.Member), pair.Series.Read(notation.Replace(" - ", "-", StringComparison.Ordinal).Replace(" = ", "=", StringComparison.Ordinal)));
            });

        Assert.True(ScaleSeries.Iso5455.Read("1:3").IsNone);
        DrawingScale quarterInchPerFoot = DrawingScale.Parse("1:48").ThrowIfFail();
        DrawingScale oneInchPerTwentyFeet = DrawingScale.Parse("1:240").ThrowIfFail();
        Assert.Equal(Some("1/4\" = 1' - 0\""), ScaleSeries.Architectural.Notation(quarterInchPerFoot));
        Assert.True(ScaleSeries.Architectural.Read("11/2\" = 1'-0\"").IsNone);
        Assert.Equal(Some("1\" = 20' - 0\""), ScaleSeries.Engineering.Notation(oneInchPerTwentyFeet));
    }

    [Fact]
    public void ScaleSeriesValidatedRejectsEmptyAndDeduplicatesMembers() {
        Expect.FailedReason(ScaleSeries.Validated([], static s => Some(s.ToString())), DraftingReason.NoEntries);
        DrawingScale oneToTen = DrawingScale.Parse("1:10").ThrowIfFail();
        DrawingScale oneToTwenty = DrawingScale.Parse("1:20").ThrowIfFail();
        ScaleSeries series = ScaleSeries.Validated([oneToTwenty, oneToTen, oneToTwenty], static s => Some(s.ToString())).ThrowIfFail();
        Assert.Equal([oneToTwenty, oneToTen], series.Members);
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
    [InlineData(double.PositiveInfinity, 0.5d)]
    [InlineData(0d, 0.5d)]
    [InlineData(-0.02d, 0.5d)]
    [InlineData(double.NaN, 0.5d)]
    [InlineData(double.NegativeInfinity, 0.5d)]
    [InlineData(0.02d, -0.01d)]
    [InlineData(0.02d, double.NaN)]
    [InlineData(0.02d, double.PositiveInfinity)]
    public void NearestReturnsNoneForInvalidRatioOrTolerance(double ratio, double tolerance)
        => Assert.True(ScaleSeries.Iso5455.Nearest(ratio, tolerance).IsNone);
}
