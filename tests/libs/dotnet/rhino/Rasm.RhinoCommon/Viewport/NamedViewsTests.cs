using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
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

    private static IO<(RhinoView View, NamedViewRestore Restore)> Saved(RhinoDoc doc)
        => from wide in RhinoHost.View(doc, "Wide", DefinedViewportProjection.Perspective, s_wide)
           from tall in RhinoHost.View(doc, "Tall", DefinedViewportProjection.Perspective, s_tall)
           from sized in IO.lift(() => Viewports.Resize(wide, s_wide).Bind(_ => Viewports.Resize(tall, s_tall)))
           let name = StateName.Validated(nameof(NamedViewsTests)).ThrowIfFail()
           from stored in NamedStates.Apply(doc, [new NamedViewState(name, new ViewportTarget.Serial(wide.RuntimeSerialNumber))])
           select (tall, new NamedViewRestore(name, new ViewportSet.One(new ViewportTarget.Serial(tall.RuntimeSerialNumber)), new RestorePacing.Immediate(MatchAspect: true)));

    [Fact]
    public async Task RestoringAWideViewFitsItsFrustumInsideTheTallPort() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Size size, double aspect) = await RhinoHost.RunAsync(RhinoHost.Native(
            from saved in Saved(doc)
            from restored in NamedStates.Apply(doc, [saved.Restore])
            select (saved.View.MainViewport.Size, saved.View.MainViewport.FrustumAspect)));
        Assert.Equal(new Size(320, 160), size);
        Assert.Equal(2d, aspect, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task APlacedCameraSavesItsLocationAndTargetWithoutMovingTheSourceViewport() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (CameraPose Before, CameraPose After, CameraPose Placed, CameraPose Saved) result = await RhinoHost.RunAsync(RhinoHost.Native(
            from view in RhinoHost.View(doc, "Camera source", DefinedViewportProjection.Perspective, s_wide)
            let source = new ViewportTarget.Serial(view.RuntimeSerialNumber)
            from before in new CameraSource.Port(source).Read(doc)
            let location = before.Pose.Frame.Origin + before.Window.Near * before.Pose.Frame.XAxis
            from placed in IO.lift(before.Pose.Aimed(location, before.Pose.Target, Vector3d.ZAxis))
            from name in IO.lift(StateName.Validated("Placed camera"))
            from saved in NamedStates.Apply(doc, [new NamedViewState(name, source) {
                Stage = (copy, _) => IO.lift(() => placed.Write(copy)),
            }])
            from stored in new CameraSource.Named(name).Read(doc)
            from after in new CameraSource.Port(source).Read(doc)
            select (before.Pose, after.Pose, placed, stored.Pose)));
        Assert.Equal(result.Before, result.After);
        Assert.InRange(result.Saved.Frame.Origin.DistanceTo(result.Placed.Frame.Origin), 0d, RhinoMath.SqrtEpsilon);
        Assert.InRange(result.Saved.Target.DistanceTo(result.Placed.Target), 0d, RhinoMath.SqrtEpsilon);
        Assert.InRange(Vector3d.VectorAngle(result.Saved.Frame.ZAxis, result.Placed.Frame.ZAxis), 0d, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task AFailedBatchRestoresThePortSizeFromBeforeTheAspectChange() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Size restored = await RhinoHost.RunAsync(RhinoHost.Native(
            from saved in Saved(doc)
            let rejected = new NamedViewState(StateName.Validated("Rejected").ThrowIfFail(), new ViewportTarget.Serial(saved.View.RuntimeSerialNumber)) {
                Stage = (_, _) => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, saved.View.MainViewport.Size)),
            }
            from attempt in IO.liftVAsync(env => NamedStates.Apply(doc, [saved.Restore, rejected]).RunSafeAsync(env))
            from failed in IO.lift(() => Assert.Equal(new Size(320, 160), Expect.FailedReason(attempt, RhinoReason.Declined).Subject))
            select saved.View.MainViewport.Size));
        Assert.Equal(s_tall, restored);
    }

    [Fact]
    public async Task ARestoreDisablingTheConstructionPlaneKeepsTheTargetPlaneAndTheApplicationSetting() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Plane tilted = new(new Point3d(5d, 5d, 5d), Vector3d.XAxis, Vector3d.ZAxis);
        (Plane keptPlane, bool settingBefore, bool settingAfter) = await RhinoHost.RunAsync(RhinoHost.Native(
            from saved in Saved(doc)
            from setting in IO.lift(static () => ViewSettings.DefinedViewSetCPlane)
            from placed in IO.lift(() => saved.View.MainViewport.SetConstructionPlane(tilted))
            from restored in NamedStates.Apply(doc, [saved.Restore with { ConstructionPlane = HostSetting.Disabled }])
            from kept in IO.lift(() => (Plane: saved.View.MainViewport.ConstructionPlane(), Setting: ViewSettings.DefinedViewSetCPlane))
            select (kept.Plane, setting, kept.Setting)));
        Assert.InRange(keptPlane.Origin.DistanceTo(tilted.Origin), 0d, RhinoMath.SqrtEpsilon);
        Assert.InRange(Vector3d.VectorAngle(keptPlane.ZAxis, tilted.ZAxis), 0d, RhinoMath.SqrtEpsilon);
        Assert.Equal(settingBefore, settingAfter);
    }
}
