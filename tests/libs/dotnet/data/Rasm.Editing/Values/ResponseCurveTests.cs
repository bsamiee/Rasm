using Rasm.Editing.Values;
using Rasm.Testing;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ResponseCurveTests {
    private static UnitPoint At(float x, float y) => new(Fraction.Clamped(x), Fraction.Clamped(y));

    [Fact]
    public void TwoKnotsAtOnePlaceStepAndKnotsOutOfOrderAreRefused() {
        ResponseCurve step = ResponseCurve.Validated([At(0f, 0f), At(0.5f, 0f), At(0.5f, 1f), At(1f, 1f)]).ThrowIfFail();

        Assert.Equal(Fraction.MinValue, step.At(Fraction.Clamped(float.BitDecrement(0.5f))));
        Assert.Equal(Fraction.MaxValue, step.At(Fraction.Half));
        Expect.FailedReason(ResponseCurve.Validated([At(0.5f, 0f), At(0f, 1f)]), EditingReason.Order);
        Expect.FailedReason(ResponseCurve.Validated([At(0.5f, 0f)]), EditingReason.Missing);
    }

    [Theory]
    [InlineData(0.2f)]
    [InlineData(0.6f)]
    [InlineData(0.9f)]
    public void AReversedStepCurveGivesTheLevelOfTheOppositePlace(float at) {
        ResponseCurve stairs = ResponseCurve.Validated([At(0f, 0.1f), At(0.3f, 0.5f), At(0.7f, 0.9f)], ResponseBlend.Step).ThrowIfFail();

        Assert.Equal(stairs.At(Fraction.Clamped(1f - at)), stairs.Reversed().ThrowIfFail().At(Fraction.Clamped(at)));
    }
}
