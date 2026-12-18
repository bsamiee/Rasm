using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Viewport;

public sealed class MotionTests(Fixtures fixtures) {

    [Fact]
    public void AnOrbitPastHalfATurnTakesTheShortArcWithoutCuttingThroughItsTarget()
        => ModelGrid.Point.Select(Gen.Int[181, 350], Gen.Int[1, 99]).Sample(static (target, degrees, percent) => {
            double angle = RhinoMath.ToRadians(degrees);
            double share = percent / 100d;
            double arc = (angle - Math.Tau) * share;
            Vector3d away = new(Math.Sin(angle), 0, Math.Cos(angle));
            CameraPose start = new(new Plane(target + 10d * Vector3d.ZAxis, Vector3d.XAxis, Vector3d.YAxis),
                target, new CameraLens.Perspective(Math.PI / 4d));
            CameraPose end = start with { Frame = new Plane(target + 10d * away, Vector3d.CrossProduct(Vector3d.YAxis, away), Vector3d.YAxis) };

            CameraPose at = start.Toward(end)(share).ThrowIfFail();

            Point3d expected = target + new Vector3d(10d * Math.Sin(arc), 0d, 10d * Math.Cos(arc));
            RhinoHost.PointsClose(expected, at.Frame.Origin, s_close.Absolute);
            Assert.InRange(Vector3d.VectorAngle(at.Frame.ZAxis, at.Frame.Origin - target), 0d, s_close.Angle);
        });

    [Fact]
    public async Task TwoPointProjectionKeepsTheRequestedLocationAfterRhinoAdjustsTheCamera() {
        Point3d eye = new(8, 4, 13);
        Point3d target = new(1, 2, 4);
        Vector3d up = Vector3d.ZAxis;
        Vector3d away = eye - target;
        Vector3d right = Vector3d.CrossProduct(up, away);
        CameraPose pose = new(new Plane(eye, right, Vector3d.CrossProduct(away, right)), target,
            new CameraLens.TwoPoint(RhinoMath.ToRadians(35d), up));

        (bool twoPoint, Point3d location, Point3d aimed) = await RhinoHost.RunAsync(IO.lift(() => {
            using RhinoViewport viewport = new();
            using ViewportInfo camera = new(viewport);
            Assert.True(camera.ChangeToParallelProjection(symmetricFrustum: true));
            return pose.Write(camera).Map(_ => (camera.IsTwoPointPerspectiveProjection, camera.CameraLocation, camera.TargetPoint));
        }).OnMainThread);

        Assert.True(twoPoint);
        RhinoHost.PointsClose(eye, location, s_close.Absolute);
        RhinoHost.PointsClose(target, aimed, s_close.Absolute);
    }

    [Fact(Timeout = 30_000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task PausingRejectsOldTicksAndRetargetingRestartsFromTheLastVisiblePose() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Vector3d stride = new(8, -4, 0);
        Atom<Seq<Func<NodaTime.Duration, bool>>> ticks = Atom(Seq<Func<NodaTime.Duration, bool>>());
        await RhinoHost.RunAsync(RhinoHost.Bound(
            from view in RhinoHost.View(doc, nameof(MotionTests), DefinedViewportProjection.Perspective, new System.Drawing.Size(320, 240))
            let target = new ViewportTarget.Serial(view.RuntimeSerialNumber)
            let viewport = view.ActiveViewport
            let opening = viewport.CameraLocation
            from camera in new CameraSource.Port(target).Read(doc)
            let move = new CameraMove(new ViewportSet.One(target), Shift(camera.Pose, stride), NodaTime.Duration.FromSeconds(4), identity, new Redraw.Silent()) {
                Clock = TimeProvider.System,
                Frames = Some<Func<Func<NodaTime.Duration, bool>, IO<Unit>>>(tick => ticks.SwapIO(held => held.Add(tick)).Map(unit)),
            }
            from motion in move.Drive(doc)
            from started in IO.lift(() => {
                Assert.True(ticks.Value[0](NodaTime.Duration.Zero));
                Assert.True(ticks.Value[0](NodaTime.Duration.FromSeconds(2)));
                RhinoHost.PointsClose(opening + stride / 2d, viewport.CameraLocation, s_close.Absolute);
            })
            from paused in motion.Pause()
            from redirected in motion.Retarget(Shift(camera.Pose, -stride))
            from resumed in motion.Resume()
            from advanced in IO.lift(() => {
                Assert.False(ticks.Value[0](NodaTime.Duration.FromSeconds(50)));
                Assert.True(ticks.Value[1](NodaTime.Duration.FromSeconds(60)));
                RhinoHost.PointsClose(opening + stride / 2d, viewport.CameraLocation, s_close.Absolute);
                Assert.True(ticks.Value[1](NodaTime.Duration.FromSeconds(62)));
                RhinoHost.PointsClose(opening - stride / 4d, viewport.CameraLocation, s_close.Absolute);
                Assert.False(ticks.Value[1](NodaTime.Duration.FromSeconds(64)));
                RhinoHost.PointsClose(opening - stride, viewport.CameraLocation, s_close.Absolute);
            })
            from completed in motion.Completed
            select unit)).WaitAsync(TestContext.Current.CancellationToken);
    }

    [Theory(Timeout = 30_000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [InlineData(4, new[] { 5, 6, 7, 11 }, new[] { 0d, 0.25d, 0.5d, 1d })]
    [InlineData(0, new[] { 3 }, new[] { 1d })]
    public async Task ADelayedFirstTickStartsTheClockAndTheLastTickUsesTheCurvesEndpoint(int span, int[] ticks, double[] expected) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Atom<Seq<double>> shares = Atom(Seq<double>());
        Vector3d offset = new(10, -4, 3);
        ((Point3d Eye, Point3d Target) opening, Point3d eye, Point3d targetPoint) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from view in RhinoHost.View(doc, nameof(MotionTests), DefinedViewportProjection.Perspective, new System.Drawing.Size(300, 200))
            let target = new ViewportTarget.Serial(view.RuntimeSerialNumber)
            let port = view.ActiveViewport
            let original = (Eye: port.CameraLocation, Target: port.CameraTarget)
            from start in new CameraSource.Port(target).Read(doc).Map(static read => read.Pose)
            let end = Shift(start, offset)
            let move = new CameraMove(new ViewportSet.One(target), end, NodaTime.Duration.FromSeconds(span), share => {
                _ = shares.Swap(held => held.Add(share));
                return share * share / 2d;
            }, new Redraw.Silent()) {
                Clock = TimeProvider.System,
                Frames = Some<Func<Func<NodaTime.Duration, bool>, IO<Unit>>>(tick => IO.lift(() => toSeq(ticks).Iter(at => ignore(tick(NodaTime.Duration.FromSeconds(at)))))),
            }
            from handle in move.Drive(doc)
            from completed in handle.Completed
            select (original, port.CameraLocation, port.CameraTarget))).WaitAsync(TestContext.Current.CancellationToken);

        Assert.Equal(expected, shares.Value);
        RhinoHost.PointsClose(opening.Eye + offset / 2d, eye, s_close.Absolute);
        RhinoHost.PointsClose(opening.Target + offset / 2d, targetPoint, s_close.Absolute);
    }

    [Fact]
    public void TwoPointUpTurningToItsOppositeStaysUnitAndClosesTheHalfTurnEvenly()
        => ModelGrid.Direction.Select(ModelGrid.Fraction).Sample(static (up, t) => {
            CameraLens.TwoPoint near = new(double.Pi / 4d, up);
            CameraLens.TwoPoint shown = Assert.IsType<CameraLens.TwoPoint>(near.Toward(near with { Up = -up })(t));
            double traveled = double.Atan2(Vector3d.CrossProduct(up, shown.Up).Length, up * shown.Up);

            Assert.Equal(1d, shown.Up.Length, s_close.Angle);
            Assert.Equal(t * double.Pi, traveled, s_close.Angle);
        });

    private static CameraPose Shift(CameraPose pose, Vector3d offset) => pose with { Frame = pose.Frame with { Origin = pose.Frame.Origin + offset }, Target = pose.Target + offset };

    private static readonly Tolerances s_close = Tolerances.Validated(1e-6, 0.01, 1e-6).ThrowIfFail();
}
