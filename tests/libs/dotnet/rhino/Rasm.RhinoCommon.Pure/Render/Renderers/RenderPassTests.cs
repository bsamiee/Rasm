using System.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Render.Renderers;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render.Renderers;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderPassTests {
    private static readonly CameraView s_view = new(
        new CameraPose(Plane.WorldXY, new Point3d(0, 0, -10), new CameraLens.Perspective(Math.PI / 4)), new FrustumWindow(-1, 1, -1, 1, 1, 50), new Size(100, 100), default);
    private static readonly RenderProgress s_progress = new(s_view.Pixels, Instant.FromUnixTimeSeconds(0), Pass: 0, Limit: None);
    private static readonly PassState s_drawn = After(new PassState(s_view, 0u), SceneChanges.None).Drawn;
    private static readonly SceneChanges s_dragged = new() { Transforms = HashMap((1u, Transform.Translation(1d, 0d, 0d))) };
    private static readonly SceneChanges s_relit = new() { Skylight = new SceneSkylight(Enabled: true, UsesCustomEnvironment: false, ShadowIntensity: 1d) };

    private static CameraView From(Plane frame) => s_view with { Pose = s_view.Pose with { Frame = frame, Target = frame.Origin - 10d * frame.ZAxis } };

    private static PassState After(PassState state, SceneChanges changes, CameraView? camera = null, RenderProgress? progress = null)
        => state.After(changes, camera ?? s_view, progress ?? s_progress, PassState.Overlap);

    [Fact]
    public void APassIsCutIntoAreasOfWhichTheFirstBringsItsChangesAndTheLastClosesIt() {
        CameraView camera = s_view with { Pixels = new Size(5, 3) };
        RenderPass pass = new(0, new Rectangle(default, camera.Pixels), camera) { Changes = s_dragged };

        Assert.Equal<(Rectangle, bool, bool, SceneChanges)>([
            (new Rectangle(0, 0, 2, 2), true, false, s_dragged), (new Rectangle(2, 0, 2, 2), false, false, SceneChanges.None), (new Rectangle(4, 0, 1, 2), false, false, SceneChanges.None),
            (new Rectangle(0, 2, 2, 1), false, false, SceneChanges.None), (new Rectangle(2, 2, 2, 1), false, false, SceneChanges.None), (new Rectangle(4, 2, 1, 1), false, true, SceneChanges.None),
        ], RenderPass.Areas(camera.Pixels, Some(new Size(2, 2))).Map(pass.In).Map(static each => (each.Area, each.Opens, each.Closes, each.Changes)));
    }

    [Fact]
    public void HistoryOutlivesASmallMoveOfTheCameraOrAWallAndNoCutResizeRestartOrNewLight() {
        Assert.All(
            Seq(After(s_drawn, SceneChanges.None, From(Plane.WorldXY with { Origin = new Point3d(1d, 0d, 0d) })), After(s_drawn, s_dragged)),
            static state => Assert.Equal(Some(s_view), state.Pass(0).Previous));
        Assert.All(
            Seq(
                After(s_drawn, SceneChanges.None, From(Plane.WorldXY with { Origin = new Point3d(1_000d, 0d, 0d) })),
                After(s_drawn, SceneChanges.None, From(Plane.WorldXY with { Origin = new Point3d(0d, 10d, -10d), YAxis = -Vector3d.ZAxis, ZAxis = Vector3d.YAxis })),
                After(s_drawn, SceneChanges.None, s_view.Sized(new Size(200, 100)).ThrowIfFail()),
                After(s_drawn, SceneChanges.None, progress: s_progress.Restarted(s_progress.Started)),
                After(s_drawn, s_relit)),
            static state => Assert.True(state.Pass(0).Previous.IsNone));
    }

    [Fact]
    public void HistoryForgottenForNewLightComesBackOnlyOnceAPassIsDrawn() {
        PassState relit = After(s_drawn, s_relit);

        Assert.True(After(relit, s_dragged).Previous.IsNone);
        Assert.Equal(Some(s_view), After(relit.Drawn, s_dragged).Previous);
    }
}

public sealed class RenderProgressTests {
    private static readonly RenderProgress s_running = new(new Size(3, 2), At(0), Pass: 5, Limit: Some(4)) { Frame = Some(1u) };

    private static readonly RenderControl s_paused = s_running.Control with { Paused = true };

    private static Instant At(int seconds) => Instant.FromUnixTimeSeconds(seconds);

    [Fact]
    public void PausingTwiceAndResumingTwiceLeavesOutThePauseOnce() {
        RenderProgress resumed = s_running
            .With(s_paused, At(2)).With(s_paused, At(5))
            .With(s_running.Control, At(11)).With(s_running.Control, At(15));

        Assert.Equal((At(9), Option<Instant>.None), (resumed.Started, resumed.PausedAt));
    }

    [Fact]
    public void AFrameIsDoneAtItsLimitOnceConvergedOrFailedAndACaptureWithoutALimitAfterOnePass() {
        RenderProgress unlimited = s_running.With(s_running.Control with { Limit = None }, At(0));

        Assert.All(
            Seq(s_running, unlimited with { ForCapture = true }, unlimited.Passed(Some(1d), 1u), unlimited with { Frame = None, Failed = true }),
            static done => Assert.True(done.Completed));
        Assert.All(
            Seq(unlimited, s_running.With(s_running.Control with { Limit = Some(6) }, At(0)), s_running.With(s_running.Control with { Locked = true }, At(0)), s_running with { Frame = None }),
            static going => Assert.False(going.Completed));
        Assert.Equal([Some(1d), Some(0.5d), None], Seq(s_running, s_running with { Limit = Some(10) }, unlimited).Map(static shown => shown.Share));
    }

    [Fact]
    public void AChangeStartsThePassesAgainUnderThePictureAlreadyShownAndEndsAPause() {
        RenderProgress shown = s_running.Passed(None, 7u).With(s_paused, At(0));
        RenderProgress changed = shown.Changed(At(0));

        Assert.Equal((0, Some(7u), Option<Instant>.None, false), (changed.Pass, changed.Frame, changed.PausedAt, changed.Completed));
        Assert.True(shown.Resized(new Size(4, 4), At(0)).Frame.IsNone);
    }
}
