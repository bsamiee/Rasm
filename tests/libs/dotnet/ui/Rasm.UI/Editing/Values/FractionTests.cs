using Rasm.Testing;
using Rasm.UI.Editing.Values;
using Xunit;

namespace Rasm.UI.Tests.Editing.Values;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FractionTests {

    // --- [FRACTION]

    [Theory]
    [InlineData(0f)]
    [InlineData(0.25f)]
    [InlineData(1f)]
    public void FractionValidatedAcceptsUnitInterval(float value) => Assert.Equal(value, (float)Fraction.Validated(value).ThrowIfFail());

    [Theory]
    [InlineData(-0.0001f)]
    [InlineData(1.0001f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity)]
    public void FractionValidatedRejectsOutsideUnitInterval(float value) => Expect.FailedReason(Fraction.Validated(value), UIReason.Range);

    [Fact]
    public void FractionComplementMidpointAndTowardObeyUnitIntervalArithmetic() {
        Fraction quarter = Fraction.Validated(0.25f).ThrowIfFail();
        Fraction threeQuarters = Fraction.Validated(0.75f).ThrowIfFail();

        Assert.Equal(0.75f, (float)quarter.Complement, precision: 6);
        Assert.Equal(0.5f, (float)quarter.Midpoint(threeQuarters), precision: 6);
        Assert.Equal(0.5f, (float)quarter.Toward(threeQuarters, 0.5f).IfNone(Fraction.MinValue), precision: 6);
        Assert.Equal(1f, (float)quarter.Toward(threeQuarters, 5f).IfNone(Fraction.MinValue), precision: 6);
        Assert.Equal(0f, (float)quarter.Toward(threeQuarters, -5f).IfNone(Fraction.MaxValue), precision: 6);
        Assert.True(quarter.Toward(threeQuarters, float.NaN).IsNone);
    }

    [Theory]
    [InlineData(-1, new float[0])]
    [InlineData(0, new float[0])]
    [InlineData(1, new[] { 0f })]
    [InlineData(2, new[] { 0f, 1f })]
    [InlineData(5, new[] { 0f, 0.25f, 0.5f, 0.75f, 1f })]
    public void FractionPartitionDividesUnitIntervalAndHandlesNonPositiveCounts(int count, float[] expected) {
        Seq<float> actual = Fraction.Partition(count).Map(static f => (float)f);
        Assert.Equal(toSeq(expected), actual);
    }

    // --- [FACTOR]

    [Theory]
    [InlineData(0f)]
    [InlineData(-1f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity)]
    public void FactorValidatedRejectsNonPositiveOrNonFinite(float value) => Expect.FailedReason(Factor.Validated(value), UIReason.Range);
}
