using CsCheck;
using Rasm.Editing.Values;
using Rasm.Testing;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FractionTests {
    [Fact]
    public void AFractionHoldsBothEndsOfItsRangeAndRefusesWhatLiesPastThem() {
        Assert.All(Seq(0f, 1f), static value => Assert.Equal(value, (float)Fraction.Validated(value).ThrowIfFail()));
        Assert.All(Seq(-float.Epsilon, float.BitIncrement(1f), float.NaN, float.PositiveInfinity, float.NegativeInfinity), static value => Expect.FailedReason(Fraction.Validated(value), EditingReason.Range));
    }

    [Fact]
    public void ACheckedFactorRefusesZeroNegativeAndNonfiniteInputs()
        => Assert.All(Seq(0f, -float.Epsilon, float.NaN, float.PositiveInfinity, float.NegativeInfinity), static value => Expect.FailedReason(Factor.Validated(value), EditingReason.Range));

    [Theory]
    [InlineData(-5f, 0f)]
    [InlineData(5f, 1f)]
    public void ExtrapolatedFractionsStopAtTheReachedEndpoint(float progress, float endpoint) {
        Fraction from = Fraction.Clamped(0.25f);
        Fraction to = Fraction.Clamped(0.75f);

        Assert.Equal(Some(endpoint), from.Toward(to, progress).Map(static held => (float)held));
    }

    [Fact]
    public void UndefinedProgressCannotMoveEvenAStationaryFractionToZero()
        => Assert.All(Seq(float.PositiveInfinity, float.NegativeInfinity, float.NaN), static progress => Assert.Equal(None, Fraction.Half.Toward(Fraction.Half, progress)));

    [Fact]
    public void APartitionSpansTheWholeRangeInEqualIntervals()
        => Gen.Int[2, 1025].Sample(static count => {
            Seq<float> points = Fraction.Partition(count).Map(static point => (float)point);

            Assert.Equal(count, points.Count);
            Assert.Equal(0f, points[0]);
            Assert.Equal(1f, points[count - 1]);
            Assert.All(points.Zip(points.Tail), step => Assert.Equal(1f / (count - 1), step.Second - step.First, 1.5e-7f));
        });
}
