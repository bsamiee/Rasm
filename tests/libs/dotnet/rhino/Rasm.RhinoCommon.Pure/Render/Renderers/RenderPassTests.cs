using System.Drawing;
using Rasm.RhinoCommon.Render.Renderers;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Testing;
using Rhino.Geometry;
using NodaTime;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render.Renderers;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderPassTests {
    private static readonly CameraView s_view = new(
        new CameraPose(new Plane(Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis), new Point3d(0, 0, -10), new CameraLens.Perspective(Math.PI / 4)),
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
        CameraView panned = From(new Plane(new Point3d(1d, 0d, 0d), Vector3d.XAxis, Vector3d.YAxis));
        CameraView elsewhere = From(new Plane(new Point3d(1_000d, 0d, 0d), Vector3d.XAxis, Vector3d.YAxis));
        CameraView above = From(new Plane(new Point3d(0d, 10d, -10d), Vector3d.XAxis, -Vector3d.ZAxis));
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
