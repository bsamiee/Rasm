using CsCheck;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Viewport.Cameras;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CameraTrackTests {
    private static CameraView Standing(double depth)
        => new(new CameraPose(Plane.WorldXY, new Point3d(0, 0, -depth), new CameraLens.Perspective(Math.PI / 4)), new FrustumWindow(-1, 1, -1, 1, 1, 50), new(4, 4), default);

    [Fact]
    public void AKeyOnAFrameCutsAtThatFrameAtEveryRate()
        => Gen.Int[3, 5_000].SelectMany(static frames => Gen.Int[1, frames - 2].Select(Gen.Int[1, 240], (cut, rate) => (frames, cut, rate))).Sample(static shot => {
            CameraSequence sequence = CameraTrack.Through([
                new CameraKeyframe(Standing(10)) { Departure = None },
                new CameraKeyframe(Standing(20)) { Departure = None, Station = Some((double)shot.cut / (shot.frames - 1)) },
                new CameraKeyframe(Standing(30)),
            ], NodaTime.Duration.FromSeconds((shot.frames - 1d) / shot.rate)).Bind(track => track.Sequence(shot.rate)).ThrowIfFail();

            Assert.Equal(shot.frames, sequence.Count);
            Assert.Equal(Seq(shot.cut, shot.frames - 1), sequence.Cuts);
            Assert.Equal(Standing(10), sequence.Frame(shot.cut - 1).ThrowIfFail());
            Assert.Equal(Standing(20), sequence.Frame(shot.cut).ThrowIfFail());
            Assert.Equal(Standing(30), sequence.Frame(shot.frames - 1).ThrowIfFail());
        });

    [Fact]
    public void JoinedTracksCutOnlyWhereTheNextStartsSomewhereElse() {
        CameraTrack first = CameraTrack.Still(Standing(10), NodaTime.Duration.FromSeconds(3)).ThrowIfFail();

        CameraTrack continued = first.Then(static end => CameraTrack.Still(end, NodaTime.Duration.FromSeconds(1))).ThrowIfFail();
        CameraTrack jumped = first.Then(static _ => CameraTrack.Still(Standing(20), NodaTime.Duration.FromSeconds(1))).ThrowIfFail();

        Assert.Empty(continued.Cuts);
        Assert.Equal(0.75d, Assert.Single(jumped.Cuts));
        Assert.Equal(Standing(10), jumped.At(0.7499d).ThrowIfFail());
        Assert.Equal(Standing(20), jumped.At(0.75d).ThrowIfFail());
        Assert.Equal(2, jumped.Runs(8).Count);
    }
}
