using CsCheck;
using Rasm.Testing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Styling;
using Xunit;

namespace Rasm.UI.Tests.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TimingTests {

    // --- [EASINGS]

    [Fact]
    public void EasingValidatedRejectsOutOfRangeControlPoints() {
        Expect.FailedReason(Easing.Validated(-0.1d, 0d, 1d, 1d), UIReason.Range);
        Expect.FailedReason(Easing.Validated(0d, 0d, 1.1d, 1d), UIReason.Range);
        Expect.FailedReason(Easing.Validated(0.5d, double.NaN, 0.5d, 1d), UIReason.Range);
        Expect.FailedReason(Easing.Validated(0.5d, 0d, 0.5d, double.PositiveInfinity), UIReason.Range);

        Easing overshoot = Easing.Validated(0.34d, 1.56d, 0.64d, 1d).ThrowIfFail();
        (double progress, _) = overshoot.At(Fraction.Validated(0.4925f).ThrowIfFail()).IfNone(static () => throw new InvalidOperationException());
        Assert.Equal(1.085d, progress, precision: 5);
    }

    [Fact]
    public void EasingPresetsSatisfyEndpointsAndFiniteDifferenceDerivativeOracle() {
        Seq<Easing> presets = [Easing.Linear, Easing.Ease, Easing.EaseIn, Easing.EaseOut, Easing.EaseInOut];
        Assert.All(presets, static preset => {
            (double startProgress, double startSlope) = preset.At(Fraction.MinValue).IfNone(static () => throw new InvalidOperationException());
            (double endProgress, double endSlope) = preset.At(Fraction.MaxValue).IfNone(static () => throw new InvalidOperationException());
            Assert.Equal(0d, startProgress, precision: 5);
            Assert.Equal(1d, endProgress, precision: 5);
            Assert.True(double.IsFinite(startSlope));
            Assert.True(double.IsFinite(endSlope));
        });

        Gen.Int[0, 4].Select(Gen.Float[0.05f, 0.95f]).Sample((index, t) => {
            Easing curve = presets[index];
            const float Step = 1e-3f;
            (double pMinus, _) = curve.At(Fraction.Validated(t - Step).ThrowIfFail()).IfNone(static () => throw new InvalidOperationException());
            (double pPlus, _) = curve.At(Fraction.Validated(t + Step).ThrowIfFail()).IfNone(static () => throw new InvalidOperationException());
            (_, double slope) = curve.At(Fraction.Validated(t).ThrowIfFail()).IfNone(static () => throw new InvalidOperationException());
            double numeric = (pPlus - pMinus) / (2d * Step);
            Assert.InRange(double.Abs(slope - numeric), 0d, 1e-2d);
        });
    }

    // --- [TIMING_CURVES]

    [Theory]
    [InlineData(0.4f, 0.6f)]
    [InlineData(0f, 1.0f)]
    [InlineData(-0.375f, 1.6f)]
    public void SpringSatisfiesHarmonicOscillatorDifferentialEquationAndSettles(float bounce, float dampingRatio) {
        NodaTime.Duration response = NodaTime.Duration.FromMilliseconds(400);
        double omega = double.Tau / response.TotalSeconds;
        TimingCurve.Spring spring = new(response) { Bounce = bounce, Rest = Factor.Validated(1e-4f).ThrowIfFail(), Initial = 0.5d };

        const double Delta = 1e-3d;
        Assert.All(Seq(0.05d, 0.15d, 0.30d), t => {
            (double xPrev, double vPrev) = spring.At(NodaTime.Duration.FromSeconds(t - Delta)).IfNone(static () => throw new InvalidOperationException());
            (double xCurr, double vCurr) = spring.At(NodaTime.Duration.FromSeconds(t)).IfNone(static () => throw new InvalidOperationException());
            (double xNext, double vNext) = spring.At(NodaTime.Duration.FromSeconds(t + Delta)).IfNone(static () => throw new InvalidOperationException());

            double numericV = (xNext - xPrev) / (2d * Delta);
            double numericA = (vNext - vPrev) / (2d * Delta);
            double odeResidual = numericA + 2d * dampingRatio * omega * vCurr + omega * omega * (xCurr - 1d);

            Assert.InRange(double.Abs(vCurr - numericV), 0d, 1e-2d);
            Assert.InRange(double.Abs(odeResidual), 0d, 0.5d);
        });

        Assert.True(spring.At(NodaTime.Duration.FromSeconds(20d)).IsNone);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-100)]
    public void TimingCurvesWithNonPositiveDurationSettleImmediatelyWithoutNaNOrInfinity(int milliseconds) {
        NodaTime.Duration bad = NodaTime.Duration.FromMilliseconds(milliseconds);
        Factor rest = Factor.Validated(0.001f).ThrowIfFail();

        TimingCurve.Eased eased = new(bad, Easing.EaseOut);
        TimingCurve.Spring spring = new(bad) { Rest = rest };
        TimingCurve.Decay decay = new(bad) { Rest = rest };

        Assert.All(Seq(NodaTime.Duration.Zero, NodaTime.Duration.FromMilliseconds(10), NodaTime.Duration.FromMilliseconds(-5)), elapsed => {
            Assert.True(eased.At(elapsed).IsNone);
            Assert.True(spring.At(elapsed).IsNone);
            Assert.True(decay.At(elapsed).IsNone);
        });
    }
}
