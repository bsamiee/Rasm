using CsCheck;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Units;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display.Cameras;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MotionTests(Fixtures fixtures) {
    private static readonly Tolerances s_close = Tolerances.Validated(1e-6, 0.01, 1e-6).ThrowIfFail();

    private static Fin<CameraTrack> Shifted(CameraView start, CameraView opening, Vector3d offset, double seconds)
        => CameraTrack.Between(start, start with { Frame = opening.Frame with { Origin = opening.Frame.Origin + offset }, Target = opening.Target + offset },
            NodaTime.Duration.FromSeconds(seconds));

    private static IO<(RhinoViewport Viewport, CameraView Camera, CameraMove Move)> Staged(RhinoDoc doc, Vector3d stride, double seconds)
        => from view in RhinoProcess.Floating(doc, nameof(MotionTests), DefinedViewportProjection.Perspective, new System.Drawing.Size(320, 240))
           let target = ViewportTarget.Of(view)
           from camera in CameraView.Read(doc, target)
           select (view.ActiveViewport, camera, new CameraMove(target, start => Shifted(start, camera, stride, seconds)) {
               Clock = TimeProvider.System, Drawing = Some<Redraw>(new Redraw.Silent()),
           });

    private static CameraView Keyed(Point3d target, double angle) {
        Vector3d away = new(double.Cos(angle), double.Sin(angle), 0d);
        FrustumWindow window = new(-1d, 1d, -0.75d, 0.75d, 1d, 100d);
        return new CameraView(
            new Plane(target + 10d * away, Vector3d.CrossProduct(Vector3d.ZAxis, away), Vector3d.ZAxis), target,
            new CameraLens.Perspective(double.Atan2(window.Top, window.Near)),
            window, new System.Drawing.Size(400, 300), default);
    }

    // --- [POSES]

    [Fact]
    public void AnOrbitPastHalfATurnTakesTheShortArcWithoutCuttingThroughItsTarget()
        => ModelGrid.Frame.Select(ModelGrid.Size, Gen.Int[181, 350], Gen.Int[1, 99]).Sample(static (frame, radius, degrees, percent) => {
            Point3d target = frame.Origin;
            double angle = RhinoMath.ToRadians(degrees);
            double share = percent / 100d;
            Vector3d away = DirectionAt(angle);
            CameraView start = new(frame with { Origin = target + radius * frame.ZAxis }, target, new CameraLens.Perspective(Math.PI / 4d),
                new FrustumWindow(-1d, 1d, -1d, 1d, 1d, 100d), new System.Drawing.Size(200, 200), default);
            CameraView end = start with { Frame = new Plane(target + radius * away, Vector3d.CrossProduct(frame.YAxis, away), frame.YAxis) };

            CameraView at = start.Toward(end)(share).ThrowIfFail();

            RhinoHost.PointsClose(target, at.Target, s_close.Absolute);
            RhinoHost.PointsClose(target + radius * DirectionAt((angle - Math.Tau) * share), at.Frame.Origin, s_close.Absolute);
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
        Vector3d right = Vector3d.CrossProduct(Vector3d.ZAxis, eye - target);
        double angle = RhinoMath.ToRadians(35d);
        double half = double.Tan(angle);
        CameraView tilted = new(new Plane(eye, right, Vector3d.CrossProduct(eye - target, right)), target, new CameraLens.Perspective(angle),
            new FrustumWindow(-half, half, -half, half, 1d, 100d), new System.Drawing.Size(200, 200), default);

        (bool twoPoint, Point3d location, Point3d aimed) = await RhinoHost.RunAsync(IO.lift(() => {
            using RhinoViewport viewport = new();
            using ViewportInfo camera = new(viewport);
            Assert.True(camera.ChangeToParallelProjection(symmetricFrustum: true));
            return tilted.Upright(Vector3d.ZAxis).Bind(view => view.Write(camera)).Map(_ => (camera.IsTwoPointPerspectiveProjection, camera.CameraLocation, camera.TargetPoint));
        }).OnMainThread);

        Assert.True(twoPoint);
        RhinoHost.PointsClose(eye, location, s_close.Absolute);
        RhinoHost.PointsClose(target, aimed, s_close.Absolute);
    }

    [Fact]
    public void AnUpTurningToItsOppositeStaysUnitAndClosesTheHalfTurnEvenly()
        => ModelGrid.Frame.Select(ModelGrid.Fraction).Sample(static (frame, share) => {
            CameraView near = new(frame, frame.Origin - 10d * frame.ZAxis, new CameraLens.Perspective(double.Pi / 4d) { TwoPoint = true },
                new FrustumWindow(-1d, 1d, -1d, 1d, 1d, 100d), new System.Drawing.Size(200, 200), default);
            Vector3d shown = near.Toward(near with { Frame = new Plane(frame.Origin, -frame.XAxis, -frame.YAxis) })(share).ThrowIfFail().Frame.YAxis;
            double traveled = double.Atan2(Vector3d.CrossProduct(frame.YAxis, shown).Length, frame.YAxis * shown);

            Assert.Equal(1d, shown.Length, s_close.Angle);
            Assert.Equal(share * double.Pi, traveled, s_close.Angle);
        });

    [Fact]
    public void ParallelZoomScalesTheExtentGeometricallySoHalfwayIsTheMeanRatio() {
        CameraView halfway = Plan(1d).Toward(Plan(16d))(0.5d).ThrowIfFail();

        Assert.Equal(8d, halfway.Window.Width, precision: 9);
        Assert.Equal(4d, Assert.IsType<CameraLens.Parallel>(halfway.Lens).Extent, precision: 9);

        static CameraView Plan(double extent)
            => new(new Plane(new Point3d(0, 0, 10), Vector3d.XAxis, Vector3d.YAxis), Point3d.Origin, new CameraLens.Parallel(extent),
                new FrustumWindow(-extent, extent, -extent, extent, 1d, 100d), new System.Drawing.Size(200, 200), default);
    }

    // --- [MOVES]

    [Fact(Timeout = 30_000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task PausingRejectsOldTicksAndRetargetingRestartsFromTheLastVisiblePose() {
        Vector3d stride = new(8, -4, 0);
        Atom<Seq<Func<NodaTime.Duration, bool>>> ticks = Atom(Seq<Func<NodaTime.Duration, bool>>());
        await RhinoHost.InDocumentAsync(fixtures, doc =>
            from staged in Staged(doc, stride, seconds: 4d)
            let opening = staged.Camera.Frame.Origin
            from motion in (staged.Move with {
                Frames = Some<Func<Func<NodaTime.Duration, bool>, IO<Unit>>>(tick => ticks.SwapIO(held => held.Add(tick)).Map(unit)),
            }).Drive(doc)
            from started in IO.lift(() => {
                Assert.True(Tick(0, 0d));
                Assert.True(Tick(0, 2d));
                RhinoHost.PointsClose(opening + stride / 2d, staged.Viewport.CameraLocation, s_close.Absolute);
            })
            from paused in motion.Pause()
            from redirected in motion.Retarget(start => Shifted(start, staged.Camera, -stride, seconds: 4d))
            from resumed in motion.Resume()
            from advanced in IO.lift(() => {
                Assert.False(Tick(0, 50d));
                Assert.True(Tick(1, 60d));
                RhinoHost.PointsClose(opening + stride / 2d, staged.Viewport.CameraLocation, s_close.Absolute);
                Assert.True(Tick(1, 62d));
                RhinoHost.PointsClose(opening - stride / 4d, staged.Viewport.CameraLocation, s_close.Absolute);
                Assert.False(Tick(1, 64d));
                RhinoHost.PointsClose(opening - stride, staged.Viewport.CameraLocation, s_close.Absolute);
            })
            from completed in motion.Completed
            select unit, RhinoProcess.Bound()).WaitAsync(TestContext.Current.CancellationToken);

        bool Tick(int run, double seconds) => ticks.Value[run](NodaTime.Duration.FromSeconds(seconds));
    }

    [Theory(Timeout = 30_000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [InlineData(4d, new[] { 5d, 6d, 7d, 11d }, new[] { 0d, 1d, 2d, 4d })]
    [InlineData(0d, new[] { 3d }, new[] { 0d })]
    public async Task ADelayedFirstTickStartsTheClockAndTheLastTickShowsTheEndOfTheTrack(double seconds, double[] ticks, double[] expected) {
        Vector3d offset = new(10, -4, 3);
        Atom<Seq<double>> shown = Atom(Seq<double>());
        (CameraView opening, Point3d eye, Point3d target) = await RhinoHost.InDocumentAsync(fixtures, doc =>
            from staged in Staged(doc, offset, seconds)
            from motion in (staged.Move with {
                Shown = time => shown.SwapIO(held => held.Add(time.TotalSeconds)).Map(unit),
                Frames = Some<Func<Func<NodaTime.Duration, bool>, IO<Unit>>>(tick => IO.lift(() => toSeq(ticks).Iter(at => ignore(tick(NodaTime.Duration.FromSeconds(at)))))),
            }).Drive(doc)
            from completed in motion.Completed
            select (staged.Camera, staged.Viewport.CameraLocation, staged.Viewport.CameraTarget), RhinoProcess.Bound()).WaitAsync(TestContext.Current.CancellationToken);

        Assert.Equal(expected, shown.Value);
        RhinoHost.PointsClose(opening.Frame.Origin + offset, eye, s_close.Absolute);
        RhinoHost.PointsClose(opening.Target + offset, target, s_close.Absolute);
    }

    // --- [TRACKS]

    [Theory]
    [InlineData(3d, 5d)]
    [InlineData(9d, 11d)]
    public void ACameraFollowsTheNearestLevelWhereAMeshOverlapsASurface(double start, double expected) {
        CameraRail path = CameraRail.Through([new(0, 0, start), new(8, 0, start)]).ThrowIfFail();
        CameraRail raised;
        Interval extent = new(-2, 10);
        using (PlaneSurface floor = new(Plane.WorldXY with { Origin = new Point3d(0, 0, 2) }, extent, extent))
        using (Mesh roof = Mesh.CreateFromPlane(Plane.WorldXY with { Origin = new Point3d(0, 0, 8) }, extent, extent, 1, 1)) {
            raised = path.Above([floor, roof], height: 3, stride: 2, tolerance: s_close.Absolute).ThrowIfFail();
            Assert.True(floor.IsValid);
            Assert.True(roof.IsValid);
        }

        RhinoHost.PointsClose(new Point3d(4, 0, expected), raised.At(0.5).ThrowIfFail(), s_close.Absolute);
    }

    [Fact]
    public void AMeasuredRailKeepsItsArcLengthAfterTheSourceNurbsMovesAndCloses() {
        Arc sweep = new(Plane.WorldXY, 8d, double.Pi / 2);
        CameraRail rail;
        using (NurbsCurve curve = Assert.IsType<NurbsCurve>(sweep.ToNurbsCurve())) {
            rail = CameraRail.Of(curve).ThrowIfFail();
            Assert.True(curve.Translate(Vector3d.ZAxis));
        }

        Assert.Equal(sweep.Length, rail.Length, s_close.Absolute);
        RhinoHost.PointsClose(sweep.PointAt(sweep.Angle / 4), rail.At(0.25).ThrowIfFail(), s_close.Absolute);
    }

    [Fact]
    public void ARecordedPauseTakesTimeWhileAnOutAndBackPathKeepsBothLegs() {
        Seq<Point3d> positions = [Point3d.Origin, new(3, 0, 0), new(3, 0, 0), Point3d.Origin, new(0, 8, 0)];
        CameraRail path = CameraRail.Through(positions).ThrowIfFail();
        CameraRail recorded = CameraRail.Recorded(positions).ThrowIfFail();

        Assert.Equal(14d, path.Length);
        Assert.Equal(path.Length, recorded.Length);
        Assert.Equal([0d, 3d / 14, 6d / 14, 1d], path.Marks);
        Assert.Equal([0d, 0.25, 0.5, 0.75, 1d], recorded.Marks);
        RhinoHost.PointsClose(new Point3d(0, 1, 0), path.At(0.5).ThrowIfFail(), s_close.Absolute);
        Assert.Equal(new Point3d(3, 0, 0), recorded.At(0.375).ThrowIfFail());
    }

    [Fact]
    public void SplineKeyframesCircleAFixedTargetWhileEveryFrameStaysAimedAtIt() {
        Point3d target = new(3, -2, 1);
        Seq<CameraKeyframe> keys = Seq(0d, 70d, 160d, 230d).Map(degrees => new CameraKeyframe(Keyed(target, RhinoMath.ToRadians(degrees)))).Strict();

        Seq<CameraView> frames = CameraTrack.Through(keys, NodaTime.Duration.FromSeconds(30), CameraInterpolation.Spline)
            .Bind(static track => track.Sequence(1d)).Bind(static sequence => sequence.Frames()).ThrowIfFail();

        Assert.Equal(31, frames.Count);
        frames.Iter(frame => {
            RhinoHost.PointsClose(target, frame.Target, s_close.Absolute);
            Assert.InRange(Vector3d.VectorAngle(frame.Frame.ZAxis, frame.Frame.Origin - frame.Target), 0d, s_close.Angle);
        });
        RhinoHost.PointsClose(keys[1].View.Frame.Origin, frames[10].Frame.Origin, s_close.Absolute);
        RhinoHost.PointsClose(keys[2].View.Frame.Origin, frames[20].Frame.Origin, s_close.Absolute);
    }

    [Fact]
    public void AStationPinsItsKeyToAFrameAndHoldWaitsOnTheDepartingKeyUntilThen() {
        CameraKeyframe first = new(Keyed(Point3d.Origin, 0d)) { Departure = None };
        CameraKeyframe second = new(Keyed(Point3d.Origin, double.Pi / 2d)) { Station = Some(0.3d) };
        CameraKeyframe third = new(Keyed(Point3d.Origin, double.Pi));

        Seq<Point3d> eyes = CameraTrack.Through(Seq(first, second, third), NodaTime.Duration.FromSeconds(10))
            .Bind(static track => track.Sequence(1d)).Bind(static sequence => sequence.Frames()).ThrowIfFail()
            .Map(static frame => frame.Frame.Origin).Strict();

        eyes.Take(3).Iter(eye => RhinoHost.PointsClose(first.View.Frame.Origin, eye, s_close.Absolute));
        RhinoHost.PointsClose(second.View.Frame.Origin, eyes[3], s_close.Absolute);
        RhinoHost.PointsClose(third.View.Frame.Origin, eyes[10], s_close.Absolute);
    }
}
