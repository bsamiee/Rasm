using System.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Viewport.Cameras;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class JobFrameTests {
    [Fact]
    public async Task AStudyAcrossALeapDayNumbersItsFramesAndTimesThemByAPlaybackRateThatHasToAdvance() {
        SunWindow study = await RhinoHost.RunAsync(IO.lift(static () =>
            SunWindow.Season(new LocalDate(2024, 2, 27), new LocalDate(2024, 3, 3), new LocalTime(12, 0), Period.FromDays(2))).OnMainThread);

        Assert.Equal([new LocalDate(2024, 2, 27), new LocalDate(2024, 2, 29), new LocalDate(2024, 3, 2)], study.Frames.Map(static at => at.Date));
        Assert.Equal([(Some(0), Some(0d)), (Some(1), Some(0.5d)), (Some(2), Some(1d))],
            JobFrame.Of(study, 2d).ThrowIfFail().Map(static frame => (frame.Number.Map(static number => number.To()), frame.Time.Map(static time => time.TotalSeconds))));
        Assert.All(Seq(0d, -1d, double.NaN, double.PositiveInfinity), rate => Expect.FailedReason(JobFrame.Of(study, rate), RhinoReason.OutOfRange));
    }

    [Fact]
    public async Task AFlythroughLooksOneFrameAheadEvenWhereItsPathTurnsStraightUp() {
        Point3d start = new(3, 4, 1);
        Point3d corner = new(6, 4, 1);
        Point3d end = new(6, 4, 7);
        Point3d halfway = new(6, 4, 4);
        AnimationSequence flight = new(new AnimationKind.Flythrough(new CameraPath.FromPoints([start, corner, end])), 3, None, None, None, AnimationQuality.Draft);

        Seq<JobFrame> frames = await RhinoHost.RunAsync(RhinoHost.Headless(doc => JobFrame.Of(doc, flight, opening: Some(new CameraView(
            new CameraPose(new Plane(start, -Vector3d.YAxis, Vector3d.ZAxis), corner, new CameraLens.Perspective(double.Pi / 4d)),
            new FrustumWindow(-1d, 1d, -1d, 1d, 1d, 100d), new Size(320, 200), doc.ModelUnits)))));

        Assert.Equal(3, frames.Count);
        Assert.All(frames.Zip(Seq((Eye: start, Target: corner), (Eye: corner, Target: halfway), (Eye: halfway, Target: end))), static pair => {
            CameraPose pose = Assert.Single(pair.First.Camera.ToSeq()).Pose;
            RhinoHost.PointsClose(pair.Second.Eye, pose.Frame.Origin, 1e-8);
            RhinoHost.PointsClose(pair.Second.Target, pose.Target, 1e-8);
            RhinoHost.PointsClose(pair.Second.Target, pose.Frame.Origin - 3d * pose.Frame.ZAxis, 1e-8);
        });
    }
}
