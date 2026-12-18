using System.Runtime.CompilerServices;
using CsCheck;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Styling;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MotionTimingTests {
    private static readonly TimingCurve s_reduced = new Timing().At(MotionLevel.Less).Move;

    [Fact]
    public void ReducedMotionTurnsPhysicalCurvesIntoTheReducedFadeAndKeepsEasedCurves()
        => Gen.Int[10, 2_000].Select(Gen.Int[10, 2_000], Gen.Double[-0.9d, 0.9d]).Sample(static (response, length, bounce) => {
            NodaTime.Duration responded = NodaTime.Duration.FromMilliseconds(response);
            TimingCurve.Eased eased = new(NodaTime.Duration.FromMilliseconds(length), Easing.EaseInOut);
            rhino_transition faded = Motion.Timed(s_reduced, lessMotion: false).ThrowIfFail();

            Assert.Equal(faded, Motion.Timed(new TimingCurve.Spring(responded) { Bounce = Bounce.Validated((float)bounce).ThrowIfFail() }, lessMotion: true).ThrowIfFail());
            Assert.Equal(faded, Motion.Timed(new TimingCurve.Decay(responded), lessMotion: true).ThrowIfFail());
            Assert.Equal(Motion.Timed(eased, lessMotion: false).ThrowIfFail(), Motion.Timed(eased, lessMotion: true).ThrowIfFail());
            Assert.Equal(rhino_easing.spring, Motion.Timed(new TimingCurve.Spring(responded), lessMotion: false).ThrowIfFail().easing);
        });

    [Fact]
    public void AnInstantCurveStaysInstantAtEveryMotionLevel()
        => Assert.All(Seq(true, false), less => Assert.Equal(new rhino_transition(), Motion.Timed(new TimingCurve.Instant(), less).ThrowIfFail()));

    [Fact]
    public void EqualKeysShareOneValueWhileItIsHeld()
        => Gen.Int.Sample(static key => {
            object first = Interned.Of((Probe: nameof(EqualKeysShareOneValueWhileItIsHeld), key), static _ => new object());
            object again = Interned.Of((Probe: nameof(EqualKeysShareOneValueWhileItIsHeld), key), static _ => new object());
            object other = Interned.Of((Probe: nameof(EqualKeysShareOneValueWhileItIsHeld), key ^ 1), static _ => new object());

            Assert.Same(first, again);
            Assert.NotSame(first, other);
            GC.KeepAlive(first);
        });

    [Fact]
    public void ARefusedBuildIsRetriedOnTheNextRead() {
        Atom<int> built = Atom(0);
        (string Probe, int Key) key = (nameof(ARefusedBuildIsRetriedOnTheNextRead), 0);

        Option<object> refused = Interned.Of(key, _ => built.Swap(static count => count + 1) is 1 ? Option<object>.None : Some(new object()));
        Option<object> accepted = Interned.Of(key, _ => built.Swap(static count => count + 1) is 1 ? Option<object>.None : Some(new object()));

        Assert.True(refused.IsNone);
        Assert.True(accepted.IsSome);
        Assert.Equal(2, built.Value);
    }

    [Fact]
    public void AReleasedValueIsRebuiltInPlaceOfKeepingItAlive() {
        (string Probe, int Key) key = (nameof(AReleasedValueIsRebuiltInPlaceOfKeepingItAlive), 0);
        WeakReference<object> released = Released(key);

        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
        object rebuilt = Interned.Of(key, static _ => new object());

        Assert.False(released.TryGetTarget(out _));
        Assert.Same(rebuilt, Interned.Of(key, static _ => new object()));
        GC.KeepAlive(rebuilt);
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static WeakReference<object> Released((string Probe, int Key) key) => new(Interned.Of(key, static _ => new object()));
}
