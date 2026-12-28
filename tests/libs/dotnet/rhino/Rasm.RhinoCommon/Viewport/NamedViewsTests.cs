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
               .Bind(wide => new NamedViewState(nameof(NamedViewsTests)) { Source = new ViewportTarget.Serial(wide.RuntimeSerialNumber) }.Save(doc)).Bracket()
           from tall in RhinoHost.View(doc, "Tall", DefinedViewportProjection.Perspective, s_tall)
           select (tall, new NamedViewState(nameof(NamedViewsTests)) {
               Viewports = new ViewportTarget.Serial(tall.RuntimeSerialNumber),
               Pacing = new RestorePacing.Immediate(MatchAspect: true),
           });

    [Fact]
    public async Task AWideViewFitsInsideTheTallPortAndAFailureAfterItGivesThePortItsSizeBack() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from saved in Saved(doc)
            let port = saved.View.MainViewport
            let rejected = new NamedViewState("Rejected") {
                Source = new ViewportTarget.Serial(saved.View.RuntimeSerialNumber),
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
        (CameraPose before, CameraPose after, CameraPose placed, CameraPose saved) = await RhinoHost.RunAsync(RhinoHost.Native(
            from view in RhinoHost.View(doc, "Camera source", DefinedViewportProjection.Perspective, s_wide)
            let source = new ViewportTarget.Serial(view.RuntimeSerialNumber)
            from shown in new CameraSource.Port(source).Read(doc)
            from moved in IO.lift(shown.Pose.Aimed(shown.Pose.Frame.Origin + shown.Window.Near * shown.Pose.Frame.XAxis, shown.Pose.Target, Vector3d.ZAxis))
            let state = new NamedViewState("Placed camera") { Source = source, Camera = shown with { Pose = moved } }
            from written in state.Save(doc)
            from stored in new CameraSource.Named(state.Name).Read(doc)
            from left in new CameraSource.Port(source).Read(doc)
            select (shown.Pose, left.Pose, moved, stored.Pose)));

        Assert.Equal(before, after);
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
