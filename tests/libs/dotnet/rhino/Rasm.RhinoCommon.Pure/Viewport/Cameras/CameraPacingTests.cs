using CsCheck;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Styling;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Viewport.Cameras;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CameraPacingTests {

    private static readonly Gen<Easing> s_pacing = Gen.OneOf(Easing.Linear, Easing.Ease, Easing.EaseIn, Easing.EaseOut, Easing.EaseInOut, Easing.Smoothstep);
    private static readonly Gen<Fraction> s_share = Gen.Int[0, 1 << 24].Select(static step => Fraction.Clamped(float.ScaleB(step, -24)));

    [Fact]
    public void EveryPacingLeavesItsKeyAndArrivesAtTheNextOne()
        => s_pacing.Sample(static pacing => {
            Assert.Equal(0d, Progress(pacing, Fraction.MinValue));
            Assert.Equal(1d, Progress(pacing, Fraction.MaxValue));
        });

    [Fact]
    public void EveryPacingStaysInsideTheSegmentAndNeverRunsBackwards()
        => s_pacing.Select(s_share, s_share).Sample(static (pacing, first, second) => {
            (Fraction early, Fraction late) = first <= second ? (first, second) : (second, first);
            Assert.InRange(Progress(pacing, early), 0d, 1d);
            Assert.True(Progress(pacing, early) <= Progress(pacing, late));
        });

    [Fact]
    public void HoldKeepsTheDepartingKeyUntilTheSegmentEnds() {
        CameraView departing = new(new CameraPose(Plane.WorldXY, new Point3d(0, 0, -10), new CameraLens.Perspective(Math.PI / 4)),
            new FrustumWindow(-1, 1, -1, 1, 1, 50), new(4, 4), default);
        CameraView arriving = departing with { Pose = departing.Pose with { Target = new Point3d(0, 0, -20) } };
        CameraTrack held = CameraTrack.Through([new CameraKeyframe(departing) { Departure = None }, new CameraKeyframe(arriving)], frames: 2).ThrowIfFail();

        Gen.Double[0d, 1d].Where(static share => share < 1d).Sample(share => Assert.Equal(departing, held.At(share).ThrowIfFail()));
        Assert.Equal(arriving, held.At(1d).ThrowIfFail());
    }

    [Fact]
    public void EaseInOutIsSymmetricAboutTheSegmentMidpoint()
        => s_share.Sample(static share =>
            Assert.Equal(1d, Progress(Easing.EaseInOut, share) + Progress(Easing.EaseInOut, share.Complement), precision: 12));

    [Fact]
    public void EaseInAndEaseOutMirrorEachOther()
        => s_share.Sample(static share =>
            Assert.Equal(1d - Progress(Easing.EaseIn, share.Complement), Progress(Easing.EaseOut, share), precision: 12));

    private static double Progress(Easing pacing, Fraction share) => Assert.Single(pacing.At(share).ToSeq()).Progress;
}
