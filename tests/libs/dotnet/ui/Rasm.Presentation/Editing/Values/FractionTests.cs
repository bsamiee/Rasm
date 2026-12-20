using CsCheck;
using Rasm.Testing;
using Rasm.Presentation.Editing.Values;
using Xunit;

namespace Rasm.Presentation.Tests.Editing.Values;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FractionTests {

    // --- [FRACTIONS]

    [Theory]
    [InlineData(-float.Epsilon)]
    [InlineData(1.00000012f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity)]
    public void ACheckedFractionRejectsEverySideOfItsClosedInterval(float value) => Expect.FailedReason(Fraction.Validated(value), PresentationReason.Range);

    [Theory]
    [InlineData(0f)]
    [InlineData(1f)]
    public void ACheckedFractionKeepsBothEndpointsOfItsClosedInterval(float value) => Assert.Equal(value, (float)Fraction.Validated(value).ThrowIfFail());

    [Theory]
    [InlineData(-5f, 0f)]
    [InlineData(5f, 1f)]
    public void ExtrapolatedFractionsStopAtTheReachedEndpoint(float progress, float endpoint) {
        Fraction from = Fraction.Clamped(0.25f);
        Fraction to = Fraction.Clamped(0.75f);

        Assert.Equal(Some(endpoint), from.Toward(to, progress).Map(static held => (float)held));
    }

    [Theory]
    [InlineData(float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity)]
    [InlineData(float.NaN)]
    public void UndefinedProgressCannotMoveEvenAStationaryFractionToZero(float progress) => Assert.Empty(Fraction.Half.Toward(Fraction.Half, progress).ToSeq());

    [Fact]
    public void APartitionSpansTheWholeRangeInEqualIntervals()
        => Gen.Int[2, 1025].Sample(static count => {
            Seq<float> points = Fraction.Partition(count).Map(static point => (float)point);

            Assert.Equal(count, points.Count);
            Assert.Equal(0f, points[0]);
            Assert.Equal(1f, points[count - 1]);
            Assert.All(points.Zip(points.Tail), step => Assert.Equal(1f / (count - 1), step.Second - step.First, 1.5e-7f));
        });

    // --- [FACTORS]

    [Theory]
    [InlineData(0f)]
    [InlineData(-float.Epsilon)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity)]
    public void ACheckedFactorRefusesZeroNegativeAndNonfiniteInputs(float value) => Expect.FailedReason(Factor.Validated(value), PresentationReason.Range);
}
