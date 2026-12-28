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

    private static Fin<CameraTrack> Shifted(CameraView start, CameraPose from, Vector3d offset, double seconds)
        => start.WithPose(Shift(from, offset)).Bind(end => CameraTrack.Between(start, end, NodaTime.Duration.FromSeconds(seconds)));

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
            let move = new CameraMove(target, start => Shifted(start, camera.Pose, stride, seconds: 4d)) {
                Clock = TimeProvider.System,
                Drawing = Some<Redraw>(new Redraw.Silent()),
                Frames = Some<Func<Func<NodaTime.Duration, bool>, IO<Unit>>>(tick => ticks.SwapIO(held => held.Add(tick)).Map(unit)),
            }
            from motion in move.Drive(doc)
            from started in IO.lift(() => {
                Assert.True(ticks.Value[0](NodaTime.Duration.Zero));
                Assert.True(ticks.Value[0](NodaTime.Duration.FromSeconds(2)));
                RhinoHost.PointsClose(opening + stride / 2d, viewport.CameraLocation, s_close.Absolute);
            })
            from paused in motion.Pause()
            from redirected in motion.Retarget(start => Shifted(start, camera.Pose, -stride, seconds: 4d))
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

    [Fact(Timeout = 30_000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AViewTakenMidwayStaysWithThePersonAndRejoinsTheTrackWhereItWaited() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Vector3d stride = new(8, -4, 0);
        await RhinoHost.RunAsync(RhinoHost.Bound(
            from view in RhinoHost.View(doc, nameof(MotionTests), DefinedViewportProjection.Perspective, new System.Drawing.Size(320, 240))
            let target = new ViewportTarget.Serial(view.RuntimeSerialNumber)
            let viewport = view.ActiveViewport
            let opening = viewport.CameraLocation
            let taken = opening + new Vector3d(-3, -5, 6)
            from camera in new CameraSource.Port(target).Read(doc)
            from motion in new CameraMove(target, start => Shifted(start, camera.Pose, stride, seconds: 4d)) {
                Clock = TimeProvider.System,
                Drawing = Some<Redraw>(new Redraw.Silent()),
                Rejoin = Some(new CameraRejoin(NodaTime.Duration.FromSeconds(1))),
                Frames = Some<Func<Func<NodaTime.Duration, bool>, IO<Unit>>>(tick => IO.lift(() => {
                    Assert.True(Tick(0d));
                    Assert.True(Tick(1d));
                    viewport.SetCameraLocations(viewport.CameraTarget, taken);
                    Assert.True(Tick(1.5d));
                    RhinoHost.PointsClose(taken, viewport.CameraLocation, s_close.Absolute);
                    Assert.True(Tick(1.9d));
                    RhinoHost.PointsClose(taken, viewport.CameraLocation, s_close.Absolute);
                    Assert.True(Tick(2.9d));
                    RhinoHost.PointsClose(opening + 0.625d * stride, viewport.CameraLocation, s_close.Absolute);
                    Assert.False(Tick(4.4d));
                    RhinoHost.PointsClose(opening + stride, viewport.CameraLocation, s_close.Absolute);

                    bool Tick(double seconds) => tick(NodaTime.Duration.FromSeconds(seconds));
                })),
            }.Drive(doc)
            from completed in motion.Completed
            select unit)).WaitAsync(TestContext.Current.CancellationToken);
    }

    [Theory(Timeout = 30_000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [InlineData(1d, new[] { 0d, 0.25d, 0.5d, 0.75d, 1d })]
    [InlineData(-1d, new[] { 1d, 0.75d, 0.5d, 0.25d, 0d })]
    [InlineData(2d, new[] { 0d, 0.5d, 1d })]
    public async Task PlaybackShowsWholeFramesFromTheFirstTickInEitherDirectionAndGivesTheOpeningViewBack(double speed, double[] expected) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Atom<Seq<double>> shown = Atom(Seq<double>());
        (Point3d opening, Point3d closing) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from view in RhinoHost.View(doc, nameof(MotionTests), DefinedViewportProjection.Perspective, new System.Drawing.Size(300, 200))
            let target = new ViewportTarget.Serial(view.RuntimeSerialNumber)
            let opening = view.ActiveViewport.CameraLocation
            from camera in new CameraSource.Port(target).Read(doc)
            from motion in new CameraMove(target, start => Shifted(start, camera.Pose, new Vector3d(10, -4, 3), seconds: 1d)) {
                Clock = TimeProvider.System,
                Drawing = Some<Redraw>(new Redraw.Silent()),
                Speed = speed,
                FrameRate = Some(4d),
                Returns = true,
                Shown = time => shown.SwapIO(held => held.Add(time.TotalSeconds)).Map(unit),
                Frames = Some<Func<Func<NodaTime.Duration, bool>, IO<Unit>>>(static tick => IO.lift(() =>
                    toSeq(new[] { 5d, 5.1d, 5.26d, 5.6d, 5.99d, 6.26d }).Iter(at => ignore(tick(NodaTime.Duration.FromSeconds(at)))))),
            }.Drive(doc)
            from completed in motion.Completed
            select (opening, view.ActiveViewport.CameraLocation))).WaitAsync(TestContext.Current.CancellationToken);

        Assert.Equal(expected, shown.Value);
        RhinoHost.PointsClose(opening, closing, s_close.Absolute);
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

        Seq<CameraView> frames = CameraTrack.Through(keys, NodaTime.Duration.FromSeconds(30), CameraInterpolation.Spline)
            .Bind(static track => track.Sequence(1d)).Bind(static sequence => sequence.Frames()).ThrowIfFail();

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

        Seq<Point3d> eyes = CameraTrack.Through(Seq(first, second, third), NodaTime.Duration.FromSeconds(10))
            .Bind(static track => track.Sequence(1d)).Bind(static sequence => sequence.Frames()).ThrowIfFail()
            .Map(static frame => frame.Pose.Frame.Origin).Strict();

        eyes.Take(3).Iter(eye => RhinoHost.PointsClose(first.View.Pose.Frame.Origin, eye, s_close.Absolute));
        RhinoHost.PointsClose(second.View.Pose.Frame.Origin, eyes[3], s_close.Absolute);
        RhinoHost.PointsClose(third.View.Pose.Frame.Origin, eyes[10], s_close.Absolute);
    }

    [Fact]
    public void AWalkKeepsEyeHeightOverSlopingGroundUnderARoofWithVerticalsUpright() {
        const double Height = 1.6d;
        using Mesh slope = new();
        slope.Vertices.AddVertices([new Point3d(0, 0, 0), new Point3d(20, 0, 2), new Point3d(20, 10, 2), new Point3d(0, 10, 0)]);
        _ = slope.Faces.AddFace(0, 1, 2, 3);
        using Brep roof = new Box(Plane.WorldXY, new Interval(8, 12), new Interval(0, 10), new Interval(6, 7)).ToBrep();

        CameraTrack walk = (from opening in Keyed(new Point3d(5, 5, 4), RhinoMath.ToRadians(200d)).Upright(Vector3d.ZAxis)
                            from plan in CameraRail.Through([new Point3d(1, 5, 0), new Point3d(10, 5, 0), new Point3d(19, 5, 0)])
                            from eye in plan.Above([slope, roof], Height, stride: 0.8d, s_close.Absolute)
                            from track in CameraTrack.Along(opening, eye, eye.Ahead(3d), NodaTime.Duration.FromSeconds(12))
                            select track).ThrowIfFail();

        RhinoHost.PointsClose(new Point3d(10, 5, 1d + Height), walk.At(walk.Marks[1]).ThrowIfFail().Pose.Frame.Origin, 1e-3);
        Gen.Double[0.05d, 0.95d].Sample(share => {
            Plane frame = walk.At(share).ThrowIfFail().Pose.Frame;
            Assert.Equal(frame.Origin.X / 10d + Height, frame.Origin.Z, 1e-3);
            Assert.InRange(Vector3d.VectorAngle(Vector3d.ZAxis, frame.YAxis), 0d, s_close.Angle);
        });
    }

    [Fact]
    public void APauseSlowsToTheMarkWaitsAndLeavesAtTheSamePace() {
        CameraView start = Keyed(Point3d.Origin, 0d);
        CameraTrack paused = Shifted(start, start.Pose, new Vector3d(8, 0, 0), seconds: 8d)
            .Bind(static track => track.Paused(0.5d, NodaTime.Duration.FromSeconds(3), NodaTime.Duration.FromSeconds(2))).ThrowIfFail();

        Assert.Equal(NodaTime.Duration.FromSeconds(13), paused.Length);
        Seq((3d, 3d), (4d, 3.75d), (5d, 4d), (8d, 4d), (9d, 4.25d), (10d, 5d), (13d, 8d)).Iter(at =>
            Assert.Equal(at.Item2, paused.At(at.Item1 / 13d).ThrowIfFail().Pose.Frame.Origin.X - start.Pose.Frame.Origin.X, s_close.Absolute));
    }

    [Fact]
    public void AFullTurnRendersNoRepeatedFrameAndAReturnAfterATurnEndsWhereItBegan() {
        CameraView start = Keyed(Point3d.Origin, 0d);
        CameraSequence turn = CameraTrack.Orbit(start, new Point3d(4, 0, 0), Vector3d.ZAxis, double.Tau, NodaTime.Duration.FromSeconds(2))
            .Bind(static track => track.Sequence(24d)).ThrowIfFail();
        CameraTrack returned = CameraTrack.Orbit(start, Point3d.Origin, Vector3d.ZAxis, double.Pi / 2d, NodaTime.Duration.FromSeconds(1))
            .Bind(track => track.Then(end => CameraTrack.Between(end, start, NodaTime.Duration.FromSeconds(1)))).ThrowIfFail();

        Assert.Equal(48, turn.Count);
        Assert.False(turn.Frame(47).ThrowIfFail().SameFraming(turn.Frame(0).ThrowIfFail()));
        Assert.Empty(returned.Cuts);
        Assert.True(returned.At(1d).ThrowIfFail().SameFraming(start));
    }
}
