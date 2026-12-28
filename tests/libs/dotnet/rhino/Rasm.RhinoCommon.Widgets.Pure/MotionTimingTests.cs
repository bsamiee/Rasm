using CsCheck;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;
using Xunit;

namespace Rasm.RhinoCommon.Widgets.Pure.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MotionTimingTests {
    private static readonly TimingCurve s_reduced = new Timing().At(MotionLevel.Less).Move;

    [Fact]
    public void ReducedMotionTurnsPhysicalCurvesIntoTheReducedFadeAndKeepsEasedCurves()
        => Gen.Int[10, 2_000].Select(Gen.Int[10, 2_000], Gen.Double[-0.9d, 0.9d]).Sample(static (response, length, bounce) => {
            NodaTime.Duration responded = NodaTime.Duration.FromMilliseconds(response);
            TimingCurve.Eased eased = new(NodaTime.Duration.FromMilliseconds(length), Easing.EaseInOut);
            rhino_transition faded = PartMotion.Timed(s_reduced, lessMotion: false).ThrowIfFail();

            Assert.Equal(faded, PartMotion.Timed(new TimingCurve.Spring(responded) { Bounce = Bounce.Validated((float)bounce).ThrowIfFail() }, lessMotion: true).ThrowIfFail());
            Assert.Equal(faded, PartMotion.Timed(new TimingCurve.Decay(responded), lessMotion: true).ThrowIfFail());
            Assert.Equal(PartMotion.Timed(eased, lessMotion: false).ThrowIfFail(), PartMotion.Timed(eased, lessMotion: true).ThrowIfFail());
            Assert.Equal(rhino_easing.spring, PartMotion.Timed(new TimingCurve.Spring(responded), lessMotion: false).ThrowIfFail().easing);
        });

    [Fact]
    public void AnInstantCurveStaysInstantAtEveryMotionLevel()
        => Assert.All([true, false], static less => Assert.Equal(new rhino_transition(), PartMotion.Timed(TimingCurve.Instant, less).ThrowIfFail()));
}
