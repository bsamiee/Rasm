using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class FlythroughTests(Fixtures fixtures) {
    [Theory]
    [InlineData(6, 10, 1)]
    [InlineData(6, 4, 7)]
    public async Task TheCameraLooksOneStepAheadEvenWhenThePathTurnsStraightUp(int x, int y, int z) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Point3d start = new(3, 4, 1);
        Point3d corner = new(6, 4, 1);
        Point3d end = new(x, y, z);
        AnimationKind.Flythrough flight = new(new AnimationPath.FromPoints([start, corner, end]));
        Seq<RenderMoment> shots = await RhinoHost.RunAsync((
            from view in RhinoHost.View(doc, nameof(FlythroughTests), DefinedViewportProjection.Perspective, new Size(320, 200))
            let sequence = new AnimationSequence(flight, 3, view.MainViewport.Name, None, None, AnimationQuality.Draft)
            from moments in RenderMoment.Of(doc, sequence)
            select moments).Bracket().OnMainThread);

        Point3d halfway = corner + (end - corner) / 2d;
        Assert.Collection(shots,
            shot => Aimed(shot, start, corner),
            shot => Aimed(shot, corner, halfway),
            shot => Aimed(shot, halfway, end));

        static void Aimed(RenderMoment shot, Point3d eye, Point3d target) {
            CameraPose pose = Assert.Single(shot.Camera.ToSeq()).Pose;
            RhinoHost.PointsClose(eye, pose.Frame.Origin, 1e-8);
            RhinoHost.PointsClose(target, pose.Target, 1e-8);
            RhinoHost.PointsClose(target, pose.Frame.Origin - 3d * pose.Frame.ZAxis, 1e-8);
        }
    }
}
