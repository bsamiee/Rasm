using CsCheck;
using Rasm.Editing.Values;
using Rasm.Testing;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EasingTests {
    [Theory]
    [InlineData(-0.1d, 0d, 1d, 1d)]
    [InlineData(0d, 0d, 1.1d, 1d)]
    [InlineData(0.5d, double.NaN, 0.5d, 1d)]
    [InlineData(0.5d, 0d, 0.5d, double.PositiveInfinity)]
    public void AnEasingRefusesNonfiniteOrUnreachableControlPoints(double x1, double y1, double x2, double y2) => Expect.FailedReason(Easing.Validated(x1, y1, x2, y2), EditingReason.Range);

    [Fact]
    public void AnEasingInvertsHorizontalTimeBeforeSamplingTheVerticalCurve()
        => Gen.Int[1, 255].Sample(static step => {
            Easing asymmetric = Easing.Validated(0d, 1d / 3d, 0d, 2d / 3d).ThrowIfFail();
            float elapsed = step / 256f;
            double root = double.Cbrt(elapsed);
            (double progress, double slope) = asymmetric.At(Fraction.Validated(elapsed).ThrowIfFail()).IfNone(static () => throw new InvalidOperationException());

            Assert.Equal(root, progress, tolerance: 1e-6d);
            Assert.Equal(1d / (3d * root * root), slope, tolerance: 1e-4d);
        });

    [Fact]
    public void AFiniteOvershootingEasingRetainsItsPeakBeyondOne() {
        Easing easing = Easing.Validated(1d / 3d, 2d, 2d / 3d, 1d).ThrowIfFail();

        (double progress, _) = easing.At(Fraction.Half).IfNone(static () => throw new InvalidOperationException());

        Assert.Equal(1.25d, progress, tolerance: 1e-6d);
    }
}
