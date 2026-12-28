using System.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Render.Renderers;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Testing;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render.Renderers;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderPassTests {
    private static readonly CameraView s_view = new(
        new CameraPose(Plane.WorldXY, new Point3d(0, 0, -10), new CameraLens.Perspective(Math.PI / 4)),
        new FrustumWindow(-1, 1, -1, 1, 1, 50), new System.Drawing.Size(100, 100), default);
    private static readonly RenderProgress s_progress = new(s_view.Pixels, Instant.FromUnixTimeSeconds(0), Pass: 0, Limit: None);

    private static CameraView From(Plane frame) => s_view with { Pose = s_view.Pose with { Frame = frame, Target = frame.Origin - 10d * frame.ZAxis } };

    private static PassState After(PassState state, SceneChanges changes, CameraView camera, RenderProgress progress) => state.After(changes, camera, progress, PassState.Overlap);

    [Theory]
    [InlineData(16_000, 9_000, 1_024, 1_024)]
    [InlineData(5, 3, 8, 2)]
    public void AreasCoverAFrameOnceAndOneOpensAndOneClosesThePass(int width, int height, int across, int down) {
        CameraView camera = s_view with { Pixels = new System.Drawing.Size(width, height) };
        RenderPass pass = new(0, new Rectangle(System.Drawing.Point.Empty, camera.Pixels), camera) { Changes = new SceneChanges { Materials = HashMap((1u, 2u)) } };
        Seq<RenderPass> passes = RenderPass.Areas(camera.Pixels, Some(new System.Drawing.Size(across, down))).Map(pass.In).Strict();
        Assert.Equal((long)width * height, passes.Sum(static each => (long)each.Area.Width * each.Area.Height));
        Assert.All(passes, each => Assert.True(pass.Area.Contains(each.Area) && each.Area.Width <= across && each.Area.Height <= down));
        Assert.True(passes[0].Opens && passes[^1].Closes);
        Assert.Equal((1, 1), (passes.Count(static each => each.Opens), passes.Count(static each => each.Closes)));
        Assert.All(passes.Tail, static each => Assert.True(each.Changes.IsEmpty));
    }

    [Fact]
    public void AMovingCameraKeepsItsHistoryAndACutForgetsIt() {
        PassState drawn = After(new PassState(s_view, 0u), SceneChanges.None, s_view, s_progress).Drawn;
        CameraView panned = From(Plane.WorldXY with { Origin = new Point3d(1d, 0d, 0d) });
        CameraView elsewhere = From(Plane.WorldXY with { Origin = new Point3d(1_000d, 0d, 0d) });
        CameraView above = From(Plane.WorldXY with { Origin = new Point3d(0d, 10d, -10d), YAxis = -Vector3d.ZAxis, ZAxis = Vector3d.YAxis });
        Assert.Equal(Some(s_view), After(drawn, SceneChanges.None, panned, s_progress).Pass(0).Previous);
        Assert.All(Seq(elsewhere, above), camera => Assert.True(After(drawn, SceneChanges.None, camera, s_progress).Pass(0).Previous.IsNone));
    }

    [Fact]
    public void NewLightForgetsHistoryUntilAPassIsDrawnAndADraggedWallKeepsIt() {
        PassState drawn = After(new PassState(s_view, 0u), SceneChanges.None, s_view, s_progress).Drawn;
        SceneChanges dragged = new() { Transforms = HashMap((1u, Transform.Translation(1d, 0d, 0d))) };
        SceneChanges relit = new() { Skylight = new SceneSkylight(Enabled: true, UsesCustomEnvironment: false, ShadowIntensity: 1d) };
        Assert.True(After(drawn, dragged, s_view, s_progress).Previous.IsSome);
        PassState abandoned = After(drawn, relit, s_view, s_progress);
        Assert.True(After(abandoned, dragged, s_view, s_progress).Previous.IsNone);
        Assert.True(After(abandoned.Drawn, dragged, s_view, s_progress).Previous.IsSome);
    }

    [Fact]
    public void AResizeOrARestartForgetsHistory() {
        PassState drawn = After(new PassState(s_view, 0u), SceneChanges.None, s_view, s_progress).Drawn;
        RenderProgress resized = s_progress.Resized(new System.Drawing.Size(200, 100), s_progress.Started);
        Assert.True(After(drawn, SceneChanges.None, s_view.Sized(resized.Size).ThrowIfFail(), resized).Previous.IsNone);
        Assert.True(After(drawn, SceneChanges.None, s_view, s_progress.Restarted(s_progress.Started)).Previous.IsNone);
    }
}

public sealed class RenderProgressTests {
    private static readonly Instant s_start = Instant.FromUnixTimeSeconds(0);

    private static RenderProgress Running(bool capture, Option<int> limit) => new(new System.Drawing.Size(3, 2), s_start, Pass: 5, limit, capture);

    [Fact]
    public void PausingTwiceAndResumingTwiceExcludesTheEntirePauseExactlyOnce() {
        RenderProgress running = Running(capture: true, Some(4))
            .With(new RenderControl.Pause(Paused: true), Instant.FromUnixTimeSeconds(2))
            .With(new RenderControl.Pause(Paused: true), Instant.FromUnixTimeSeconds(5))
            .With(new RenderControl.Pause(Paused: false), Instant.FromUnixTimeSeconds(11))
            .With(new RenderControl.Pause(Paused: false), Instant.FromUnixTimeSeconds(15));

        Assert.Equal(NodaTime.Duration.FromSeconds(6), Instant.FromUnixTimeSeconds(15) - running.Started);
        Assert.True(running.PausedAt.IsNone);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void APassLimitCannotFinishALockedOrEmptyFrameAndOnlyACaptureCanFinishWithoutALimit(bool capture) {
        RenderProgress empty = Running(capture, Some(4));
        RenderProgress locked = (empty with { Frame = Some(1u) }).With(new RenderControl.Lock(Locked: true), s_start);
        RenderProgress finished = locked.With(new RenderControl.Lock(Locked: false), s_start);

        Assert.False(empty.Completed);
        Assert.False(locked.Completed);
        Assert.True(finished.Completed);
        Assert.Equal(Some(1d), finished.Share);
        Assert.False(finished.With(new RenderControl.Limit(Some(6)), s_start).Completed);
        Assert.Equal(capture, finished.With(new RenderControl.Limit(None), s_start).Completed);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ConvergenceFinishesAnyUnlockedFrameWithoutALimitAndReadsAsFullProgress(bool capture) {
        RenderProgress converged = Running(capture, None).Passed(new PassOutcome.Converged(), 1u);

        Assert.True(converged.Completed);
        Assert.True((converged with { Limit = Some(9) }).Completed);
        Assert.Equal(Some(1d), converged.Share);
        Assert.False(converged.With(new RenderControl.Lock(Locked: true), s_start).Completed);
    }

    [Fact]
    public void AChangeStartsThePassesAgainUnderThePictureAlreadyShownAndEndsAPause() {
        RenderProgress shown = Running(capture: false, Some(4)).Passed(new PassOutcome.Refined(), 7u).With(new RenderControl.Pause(Paused: true), s_start);
        RenderProgress changed = shown.Changed(s_start);
        Assert.Equal((0, Some(7u), true), (changed.Pass, changed.Frame, changed.PausedAt.IsNone));
        Assert.False(changed.Completed);
        Assert.True(shown.Resized(new System.Drawing.Size(4, 4), s_start).Frame.IsNone);
    }

    [Fact]
    public void AFailedCaptureStillEndsTheWaitForIt() => Assert.True((new RenderProgress(new System.Drawing.Size(3, 2), s_start, 0, None, ForCapture: true) { Failed = true }).Completed);
}
