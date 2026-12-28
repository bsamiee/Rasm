using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Viewport;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class NamedViewsTests(Fixtures fixtures) {
    private static readonly Size s_wide = new(480, 240);
    private static readonly Size s_tall = new(320, 480);

    private static IO<(RhinoView View, NamedViewState State)> Saved(RhinoDoc doc)
        => from stored in RhinoHost.View(doc, "Wide", DefinedViewportProjection.Perspective, s_wide)
               .Bind(wide => new NamedViewState(nameof(NamedViewsTests)) { Source = ViewportTarget.Of(wide) }.Save(doc)).Bracket()
           from tall in RhinoHost.View(doc, "Tall", DefinedViewportProjection.Perspective, s_tall)
           select (tall, new NamedViewState(nameof(NamedViewsTests)) {
               Viewports = ViewportTarget.Of(tall),
               MatchAspect = true,
           });

    [Fact]
    public async Task AWideViewFitsInsideTheTallPortAndAFailureAfterItGivesThePortItsSizeBack() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from saved in Saved(doc)
            let port = saved.View.MainViewport
            let rejected = new NamedViewState("Rejected") {
                Source = ViewportTarget.Of(saved.View),
                Stage = _ => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, (port.Size, port.FrustumAspect))),
            }
            from attempt in IO.liftVAsync(env => Commits.Write(doc, saved.State.Restore(doc) >> rejected.Save(doc)).RunSafeAsync(env))
            from compared in IO.lift(() => {
                (Size fitted, double aspect) = Assert.IsType<(Size, double)>(Expect.FailedReason(attempt, RhinoReason.Declined).Subject);
                Assert.Equal(new Size(320, 160), fitted);
                Assert.Equal(2d, aspect, RhinoMath.SqrtEpsilon);
                Assert.Equal(s_tall, port.Size);
            })
            select unit));
    }

    [Fact]
    public async Task APlacedCameraSavesItsLocationAndTargetWithoutMovingTheSourceViewport() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (CameraView before, CameraView after, CameraView placed, CameraView saved) = await RhinoHost.RunAsync(RhinoHost.Native(
            from view in RhinoHost.View(doc, "Camera source", DefinedViewportProjection.Perspective, s_wide)
            let source = ViewportTarget.Of(view)
            from shown in CameraView.Read(doc, source)
            from moved in IO.lift(shown.Aimed(shown.Frame.Origin + shown.Window.Near * shown.Frame.XAxis, shown.Target, Vector3d.ZAxis))
            let state = new NamedViewState("Placed camera") { Source = source, Camera = moved }
            from written in state.Save(doc)
            from stored in CameraView.Read(doc, state)
            from left in CameraView.Read(doc, source)
            select (shown, left, moved, stored)));

        Assert.Equal((before.Frame, before.Target, before.Lens), (after.Frame, after.Target, after.Lens));
        RhinoHost.PointsClose(placed.Frame.Origin, saved.Frame.Origin, RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(placed.Target, saved.Target, RhinoMath.SqrtEpsilon);
        Assert.InRange(Vector3d.VectorAngle(saved.Frame.ZAxis, placed.Frame.ZAxis), 0d, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task ARestoreDisablingTheConstructionPlaneKeepsTheTargetPlaneAndTheApplicationSetting() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Plane tilted = new(new Point3d(5d, 5d, 5d), Vector3d.XAxis, Vector3d.ZAxis);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from saved in Saved(doc)
            from setting in IO.lift(static () => ViewSettings.DefinedViewSetCPlane)
            from placed in IO.lift(() => saved.View.MainViewport.SetConstructionPlane(tilted))
            from restored in (saved.State with { ConstructionPlane = HostSetting.Disabled }).Restore(doc)
            from compared in IO.lift(() => {
                Assert.True(saved.View.MainViewport.ConstructionPlane().EpsilonEquals(tilted, RhinoMath.SqrtEpsilon));
                Assert.Equal(setting, ViewSettings.DefinedViewSetCPlane);
            })
            select unit));
    }
}
