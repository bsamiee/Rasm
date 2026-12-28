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

namespace Rasm.RhinoCommon.Tests.Viewport.Cameras;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MotionTests(Fixtures fixtures) {
    private static readonly Tolerances s_close = Tolerances.Validated(1e-6, 0.01, 1e-6).ThrowIfFail();

    // --- [POSES]

    [Fact]
    public void AnOrbitPastHalfATurnTakesTheShortArcWithoutCuttingThroughItsTarget()
        => ModelGrid.Frame.Select(ModelGrid.Size, Gen.Int[181, 350], Gen.Int[1, 99]).Sample(static (frame, radius, degrees, percent) => {
            Point3d target = frame.Origin;
            double angle = RhinoMath.ToRadians(degrees);
            double share = percent / 100d;
            double arc = (angle - Math.Tau) * share;
            Vector3d away = DirectionAt(angle);
            CameraPose start = new(frame with { Origin = target + radius * frame.ZAxis }, target, new CameraLens.Perspective(Math.PI / 4d));
            CameraPose end = start with { Frame = new Plane(target + radius * away, Vector3d.CrossProduct(frame.YAxis, away), frame.YAxis) };

            CameraPose at = start.Toward(end)(share).ThrowIfFail();

            RhinoHost.PointsClose(target, at.Target, s_close.Absolute);
            RhinoHost.PointsClose(target + radius * DirectionAt(arc), at.Frame.Origin, s_close.Absolute);
            Assert.InRange(Vector3d.VectorAngle(at.Frame.ZAxis, at.Frame.Origin - target), 0d, s_close.Angle);
            Assert.InRange(Vector3d.VectorAngle(frame.YAxis, at.Frame.YAxis), 0d, s_close.Angle);

            Vector3d DirectionAt(double radians) {
                (double sin, double cos) = double.SinCos(radians);
                return sin * frame.XAxis + cos * frame.ZAxis;
            }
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

    [Fact]
    public void TwoPointUpTurningToItsOppositeStaysUnitAndClosesTheHalfTurnEvenly()
        => ModelGrid.Direction.Select(ModelGrid.Fraction).Sample(static (up, t) => {
            CameraLens.TwoPoint near = new(double.Pi / 4d, up);
            CameraLens.TwoPoint shown = Assert.IsType<CameraLens.TwoPoint>(near.Toward(near with { Up = -up })(t));
            double traveled = double.Atan2(Vector3d.CrossProduct(up, shown.Up).Length, up * shown.Up);

            Assert.Equal(1d, shown.Up.Length, s_close.Angle);
            Assert.Equal(t * double.Pi, traveled, s_close.Angle);
        });

    [Fact]
    public void ParallelZoomScalesTheExtentGeometricallySoHalfwayIsTheMeanRatio() {
        CameraView halfway = Plan(1d).Toward(Plan(16d))(0.5d).ThrowIfFail();

        Assert.Equal(8d, halfway.Window.Width, precision: 9);
        Assert.Equal(4d, Assert.IsType<CameraLens.Parallel>(halfway.Pose.Lens).Extent, precision: 9);

        static CameraView Plan(double extent)
            => new(new CameraPose(new Plane(new Point3d(0, 0, 10), Vector3d.XAxis, Vector3d.YAxis), Point3d.Origin, new CameraLens.Parallel(extent)),
                new FrustumWindow(-extent, extent, -extent, extent, 1d, 100d), new System.Drawing.Size(200, 200), default);
    }

    // --- [MOVES]

    private static CameraPose Shift(CameraPose pose, Vector3d offset) => pose with { Frame = pose.Frame with { Origin = pose.Frame.Origin + offset }, Target = pose.Target + offset };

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

    // --- [TRACKS]

    private static CameraView Keyed(Point3d target, double angle) {
        Vector3d away = new(double.Cos(angle), double.Sin(angle), 0d);
        FrustumWindow window = new(-1d, 1d, -0.75d, 0.75d, 1d, 100d);
        return new CameraView(
            new CameraPose(new Plane(target + 10d * away, Vector3d.CrossProduct(Vector3d.ZAxis, away), Vector3d.ZAxis), target,
                new CameraLens.Perspective(double.Atan2(window.Top, window.Near))),
            window, new System.Drawing.Size(400, 300), default);
    }

    [Fact]
    public void SplineKeyframesCircleAFixedTargetWhileEveryFrameStaysAimedAtIt() {
        Point3d target = new(3, -2, 1);
        Seq<CameraKeyframe> keys = Seq(0d, 70d, 160d, 230d).Map(degrees => new CameraKeyframe(Keyed(target, RhinoMath.ToRadians(degrees)))).Strict();

        Seq<CameraView> frames = CameraTrack.Through(keys, 31, CameraInterpolation.Spline).Bind(static track => track.Sample()).ThrowIfFail();

        Assert.Equal(31, frames.Count);
        frames.Iter(frame => {
            RhinoHost.PointsClose(target, frame.Pose.Target, s_close.Absolute);
            Assert.InRange(Vector3d.VectorAngle(frame.Pose.Frame.ZAxis, frame.Pose.Frame.Origin - frame.Pose.Target), 0d, s_close.Angle);
        });
        RhinoHost.PointsClose(keys[1].View.Pose.Frame.Origin, frames[10].Pose.Frame.Origin, s_close.Absolute);
        RhinoHost.PointsClose(keys[2].View.Pose.Frame.Origin, frames[20].Pose.Frame.Origin, s_close.Absolute);
    }

    [Fact]
    public void AStationPinsItsKeyToAFrameAndHoldWaitsOnTheDepartingKeyUntilThen() {
        CameraKeyframe first = new(Keyed(Point3d.Origin, 0d)) { Departure = None };
        CameraKeyframe second = new(Keyed(Point3d.Origin, double.Pi / 2d)) { Station = Some(0.3d) };
        CameraKeyframe third = new(Keyed(Point3d.Origin, double.Pi));

        Seq<Point3d> eyes = CameraTrack.Through(Seq(first, second, third), 11).Bind(static track => track.Sample()).ThrowIfFail()
            .Map(static frame => frame.Pose.Frame.Origin).Strict();

        eyes.Take(3).Iter(eye => RhinoHost.PointsClose(first.View.Pose.Frame.Origin, eye, s_close.Absolute));
        RhinoHost.PointsClose(second.View.Pose.Frame.Origin, eyes[3], s_close.Absolute);
        RhinoHost.PointsClose(third.View.Pose.Frame.Origin, eyes[10], s_close.Absolute);
    }
}
