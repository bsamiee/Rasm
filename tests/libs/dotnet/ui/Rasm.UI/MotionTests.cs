using CsCheck;
using Microsoft.Extensions.Time.Testing;
using Rasm.Testing;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Motion;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;

namespace Rasm.UI.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MotionTests {

    // --- [EASINGS]

    [Fact]
    public void EasingValidatedRejectsOutOfRangeControlPoints() {
        Expect.FailedReason(Easing.Validated(-0.1d, 0d, 1d, 1d), UIReason.Range);
        Expect.FailedReason(Easing.Validated(0d, 0d, 1.1d, 1d), UIReason.Range);
        Expect.FailedReason(Easing.Validated(0.5d, double.NaN, 0.5d, 1d), UIReason.Range);
        Expect.FailedReason(Easing.Validated(0.5d, 0d, 0.5d, double.PositiveInfinity), UIReason.Range);

        Easing overshoot = Easing.Validated(0.34d, 1.56d, 0.64d, 1d).ThrowIfFail();
        Assert.Equal(1.56d, overshoot.Y1);
    }

    [Fact]
    public void EasingPresetsSatisfyEndpointsAndFiniteDifferenceDerivativeOracle() {
        Seq<Easing> presets = [Easing.Linear, Easing.Ease, Easing.EaseIn, Easing.EaseOut, Easing.EaseInOut];
        foreach (Easing preset in presets) {
            (double startProgress, double startSlope) = preset.At(Fraction.MinValue).IfNone(static () => throw new InvalidOperationException());
            (double endProgress, double endSlope) = preset.At(Fraction.MaxValue).IfNone(static () => throw new InvalidOperationException());
            Assert.Equal(0d, startProgress, precision: 5);
            Assert.Equal(1d, endProgress, precision: 5);
            Assert.True(double.IsFinite(startSlope));
            Assert.True(double.IsFinite(endSlope));
        }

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
    [InlineData(0.6f)]
    [InlineData(1.0f)]
    [InlineData(1.6f)]
    public void SpringSatisfiesHarmonicOscillatorDifferentialEquationAndSettles(float dampingRatio) {
        Duration response = Duration.FromMilliseconds(400);
        double omega = double.Tau / response.TotalSeconds;
        TimingCurve.Spring spring = new(response, Factor.Validated(dampingRatio).ThrowIfFail(), Factor.Validated(1e-4f).ThrowIfFail()) { Initial = 0.5d };

        const double Delta = 1e-3d;
        foreach (double t in new[] { 0.05d, 0.15d, 0.30d }) {
            (double xPrev, double vPrev) = spring.At(Duration.FromSeconds(t - Delta)).IfNone(static () => throw new InvalidOperationException());
            (double xCurr, double vCurr) = spring.At(Duration.FromSeconds(t)).IfNone(static () => throw new InvalidOperationException());
            (double xNext, double vNext) = spring.At(Duration.FromSeconds(t + Delta)).IfNone(static () => throw new InvalidOperationException());

            double numericV = (xNext - xPrev) / (2d * Delta);
            double numericA = (vNext - vPrev) / (2d * Delta);
            double odeResidual = numericA + (2d * dampingRatio * omega * vCurr) + (omega * omega * (xCurr - 1d));

            Assert.InRange(double.Abs(vCurr - numericV), 0d, 1e-2d);
            Assert.InRange(double.Abs(odeResidual), 0d, 0.5d);
        }

        Assert.True(spring.At(Duration.FromSeconds(20d)).IsNone);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-100)]
    public void TimingCurvesWithNonPositiveDurationSettleImmediatelyWithoutNaNOrInfinity(int milliseconds) {
        Duration bad = Duration.FromMilliseconds(milliseconds);
        Factor rest = Factor.Validated(0.001f).ThrowIfFail();

        TimingCurve.Eased eased = new(bad, Easing.EaseOut);
        TimingCurve.Spring spring = new(bad, Factor.Unit, rest);
        TimingCurve.Decay decay = new(bad, rest);

        Assert.True(double.IsFinite(decay.Initial));

        foreach (Duration elapsed in new[] { Duration.Zero, Duration.FromMilliseconds(10), Duration.FromMilliseconds(-5) }) {
            Assert.True(eased.At(elapsed).IsNone);
            Assert.True(spring.At(elapsed).IsNone);
            Assert.True(decay.At(elapsed).IsNone);
        }
    }

    // --- [TRANSITIONS_AND_RETARGETING]

    [Fact]
    public void MorphRetargetedPreservesC1PositionAndVelocityContinuity() {
        TimingCurve.Spring curve = new(Duration.FromMilliseconds(400), Factor.Unit, Factor.Validated(1e-4f).ThrowIfFail());
        Morph<Fraction> initial = new(Fraction.MinValue, Fraction.MaxValue, Duration.Zero, curve);
        Duration cut = Duration.FromMilliseconds(120);

        float posBefore = (float)initial.At(cut);
        const double Delta = 1e-3d;
        double velBefore = ((float)initial.At(cut + Duration.FromSeconds(Delta)) - (float)initial.At(cut - Duration.FromSeconds(Delta))) / (2d * Delta);

        Morph<Fraction> retargeted = initial.Retargeted(Fraction.MinValue, cut, curve, static (from, to) => (float)to - (float)from);
        float posAfter = (float)retargeted.At(cut);
        double velAfter = ((float)retargeted.At(cut + Duration.FromSeconds(Delta)) - posAfter) / Delta;

        Assert.Equal(posBefore, posAfter, precision: 4);
        Assert.InRange(double.Abs(velAfter - velBefore), 0d, 0.25d);
    }

    [Fact]
    public void AnimationsSuppressGeometricMorphsUnderReduceMotion() {
        using Shaping shaping = new();
        Host reducedHost = CoreStateTests.DefaultHost(theme: CoreStateTests.DefaultTheme(states: [StyleState.ReduceMotion]));
        View boxA = new View.Box { Key = new Key.Named("box"), Role = StyleRole.Button, Width = new Sizing.Fixed(40f), Height = new Sizing.Fixed(20f) };
        View boxB = boxA with { Width = new Sizing.Fixed(120f) };

        Scene sceneA = Scene.Of(Cascade.Root(reducedHost.Theme, StyleSheet.Base, reducedHost.Root), boxA, reducedHost, shaping).ThrowIfFail();
        Scene sceneB = Scene.Of(Cascade.Root(reducedHost.Theme, StyleSheet.Base, reducedHost.Root), boxB, reducedHost, shaping).ThrowIfFail();

        Animations animated = Animations.Idle.Started(sceneA, sceneB, Duration.FromMilliseconds(50));
        Assert.Empty(animated.Transitions);
        Assert.Empty(animated.Transforms);
    }

    // --- [TIMERS_WITH_FAKE_TIME_PROVIDER]

    [Fact]
    public void CountdownPauseResumeAndTimersDueTrackFakeTimeProviderDeterministically() {
        FakeTimeProvider clock = new(new DateTimeOffset(2026, 1, 1, 0, 0, 0, TimeSpan.Zero));
        Duration start = Duration.FromTicks(clock.GetUtcNow().Ticks);

        Countdown running = Countdown.Started(Duration.FromMilliseconds(200), start);
        Assert.Equal(Some(start + Duration.FromMilliseconds(200)), running.Deadline);

        clock.Advance(TimeSpan.FromMilliseconds(80));
        Duration t80 = Duration.FromTicks(clock.GetUtcNow().Ticks);
        Assert.False(running.Elapsed(t80));

        Countdown paused = running.Held(held: true, t80);
        Assert.True(paused.Deadline.IsNone);
        Assert.Equal(Duration.FromMilliseconds(120), paused.Left);

        clock.Advance(TimeSpan.FromMilliseconds(500));
        Duration t580 = Duration.FromTicks(clock.GetUtcNow().Ticks);
        Assert.False(paused.Elapsed(t580));

        Countdown resumed = paused.Held(held: false, t580);
        Assert.Equal(Some(t580 + Duration.FromMilliseconds(120)), resumed.Deadline);

        Timers timers = Timers.Idle with {
            Expiries = HashMap((Seq<Key>(new Key.Named("a")), resumed)),
            Hovers = HashMap((Seq<Key>(new Key.Named("b")), Countdown.Started(Duration.FromMilliseconds(50), t580))),
        };
        Assert.Equal(Some(t580 + Duration.FromMilliseconds(50)), timers.Due);

        clock.Advance(TimeSpan.FromMilliseconds(120));
        Duration t700 = Duration.FromTicks(clock.GetUtcNow().Ticks);
        Assert.True(resumed.Elapsed(t700));
    }
}
