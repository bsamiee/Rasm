using System.Drawing;
using System.Globalization;
using System.Threading.Channels;
using CsCheck;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Viewport;

using NodaTime;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MotionTests(Fixtures fixtures) {

    // --- [POSES]

    [Fact]
    public void InterpolatingAPoseWithItselfHoldsItAtEveryProgress()
        => s_pose.Select(ModelGrid.Fraction).Sample(static (pose, t) =>
            Assert.True(pose.Toward(pose, t).ThrowIfFail().Matches(pose, s_close)));

    [Fact]
    public void PosesTurnedApartByLessThanRoundingInterpolateBetweenThem()
        => s_pose.Select(Gen.Int[1, 1000], ModelGrid.Fraction).Sample(static (pose, nudge, t) => {
            Plane turned = pose.Frame;
            turned.Rotate(nudge * 1e-12, pose.Frame.YAxis);
            Assert.True(pose.Toward(pose with { Frame = turned }, t).ThrowIfFail().Matches(pose, s_close));
        });

    [Fact]
    public void InterpolationStartsAtTheFirstPoseAndEndsAtTheSecond()
        => s_pose.Select(s_pose).Sample(static (start, end) => {
            Assert.True(start.Toward(end, 0d).ThrowIfFail().Matches(start, s_close));
            Assert.True(start.Toward(end, 1d).ThrowIfFail().Matches(end, s_close));
        });

    [Fact]
    public void InterpolatedTargetIsTheLinearBlendOfBothTargets()
        => s_pose.Select(s_pose, ModelGrid.Fraction).Sample(static (start, end, t) =>
            Assert.InRange(start.Toward(end, t).ThrowIfFail().Target.DistanceTo(start.Target + (t * (end.Target - start.Target))), 0d, s_close.Absolute));

    [Fact]
    public async Task TwoPointProjectionKeepsTheRequestedLocationAfterRhinoAdjustsTheCamera() {
        Point3d eye = new(8, 4, 13);
        Point3d target = new(1, 2, 4);
        Vector3d up = Vector3d.ZAxis;
        Vector3d away = eye - target;
        Vector3d right = Vector3d.CrossProduct(up, away);
        CameraPose pose = new(new Plane(eye, right, Vector3d.CrossProduct(away, right)), target,
            new CameraLens.TwoPoint(UnitsNet.Angle.FromDegrees(Quantities.Exact(35d)), up));

        (bool twoPoint, Point3d location, Point3d aimed) = await RhinoHost.RunAsync(IO.lift(() => {
            using RhinoViewport viewport = new();
            using ViewportInfo camera = new(viewport);
            Assert.True(camera.ChangeToParallelProjection(symmetricFrustum: true));
            Cameras.Pose(camera, pose).ThrowIfFail();
            return (camera.IsTwoPointPerspectiveProjection, camera.CameraLocation, camera.TargetPoint);
        }).OnUiThread());

        Assert.True(twoPoint);
        Assert.InRange(location.DistanceTo(eye), 0d, s_close.Absolute);
        Assert.InRange(aimed.DistanceTo(target), 0d, s_close.Absolute);
    }

    // --- [DRIVING]

    [Theory]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [InlineData(4, new[] { 0, 1, 2, 6 }, new[] { 0d, 0.25, 0.5, 1d })]
    [InlineData(4, new[] { 0, 4 }, new[] { 0d, 1d })]
    [InlineData(0, new[] { 3 }, new[] { 1d })]
    public async Task MoveHandsItsCurveEachTicksShareOfTheSpanAndEndsWhereTheCurveIsAtOne(int span, int[] ticks, double[] asked) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Channel<double> sampled = Channel.CreateUnbounded<double>();
        Atom<Seq<double>> shares = Atom(Seq<double>());
        Vector3d offset = new(10, -4, 3);
        (CameraPose opening, CameraPose ended) = await RhinoHost.RunAsync((
            from view in IO.lift(() => doc.Views.Add(nameof(MotionTests), DefinedViewportProjection.Perspective, new Rectangle(0, 0, 300, 200), floating: true))
            from start in Cameras.Read(view.MainViewport)
            let move = new CameraMove(new ViewportSet.One(new ViewportTarget.Serial(view.RuntimeSerialNumber)), Moved(start, offset), Duration.FromSeconds(span), share => {
                sampled.Writer.TryWrite(share);
                return share * share / 2d;
            }, new RedrawPolicy.Silent())
            from handle in move.Drive(doc, sink => toSeq(ticks).TraverseM(tick => sink.Post(Duration.FromSeconds(tick)) >> Paced(sampled.Reader, tick).Bind(share => IO.lift(() => shares.Swap(held => held.Add(share))))).As().Map(static _ => unit))
            from completed in Ended(handle)
            from shown in Cameras.Read(view.MainViewport)
            select (start, shown)).OnUiThread());
        Assert.Equal(asked, shares.Value);
        Assert.True(ended.Matches(Moved(opening, offset / 2d), s_close), $"{ended} against {Moved(opening, offset / 2d)}");
    }

    private static IO<Unit> Ended(MotionHandle handle)
        => IO.liftAsync(environment => handle.Completed.RunAsync(environment).AsTask().WaitAsync(TimeSpan.FromSeconds(30), TimeProvider.System, environment.Token))
            .MapFail(static error => error.Is(Errors.TimedOut) ? Error.New("the move never ended", error) : error);

    private static IO<double> Paced(ChannelReader<double> sampled, int tick)
        => IO.liftAsync(environment => sampled.ReadAsync(environment.Token).AsTask().WaitAsync(TimeSpan.FromSeconds(30), TimeProvider.System, environment.Token))
            .MapFail(error => error.Is(Errors.TimedOut) ? Error.New(string.Create(CultureInfo.InvariantCulture, $"the move never sampled the tick at {tick} s"), error) : error);

    private static CameraPose Moved(CameraPose pose, Vector3d offset) {
        Plane frame = pose.Frame;
        frame.Translate(offset);
        return pose with { Frame = frame, Target = pose.Target + offset };
    }

    // --- [LENSES]

    [Fact]
    public void PerspectiveLensAngleBlendsLinearly()
        => s_pose.Select(s_pose, s_perspective, s_perspective, ModelGrid.Fraction).Sample(static (start, end, near, far, t) =>
            Assert.Equal(
                double.Lerp(near.Angle.Radians.ToDouble(), far.Angle.Radians.ToDouble(), t),
                Assert.IsType<CameraLens.Perspective>(LensAt(start, end, near, far, t)).Angle.Radians.ToDouble(),
                s_close.Angle));

    [Fact]
    public void LensOfTheSameKindMovesNoFurtherPerStepThanItsShareOfTheWholeChange()
        => s_pose.Select(s_pose, s_alike, s_step).Sample(static (start, end, lenses, step) =>
            Assert.InRange(
                Apart(LensAt(start, end, lenses.Near, lenses.Far, step.Before), LensAt(start, end, lenses.Near, lenses.Far, step.After)),
                0d,
                ((step.After - step.Before) * Apart(lenses.Near, lenses.Far)) + s_close.Angle));

    [Fact]
    public void TwoPointUpStaysUnitAndTurnsSteadilyTowardTheEndUp()
        => s_pose.Select(s_pose, s_twoPoint, s_twoPoint, s_step).Sample(static (start, end, near, far, step) => {
            CameraLens.TwoPoint before = Assert.IsType<CameraLens.TwoPoint>(LensAt(start, end, near, far, step.Before));
            CameraLens.TwoPoint after = Assert.IsType<CameraLens.TwoPoint>(LensAt(start, end, near, far, step.After));
            Assert.Equal(1d, after.Up.Length, s_close.Angle);
            Assert.InRange(Vector3d.VectorAngle(after.Up, far.Up), 0d, Vector3d.VectorAngle(before.Up, far.Up) + s_close.Angle);
        });

    [Fact]
    public void TwoPointUpTurningToItsOppositeStaysUnitAndClosesTheHalfTurnEvenly()
        => s_pose.Select(s_pose, s_twoPoint, ModelGrid.Fraction).Sample(static (start, end, near, t) => {
            CameraLens.TwoPoint shown = Assert.IsType<CameraLens.TwoPoint>(LensAt(start, end, near, near with { Up = -near.Up }, t));
            Assert.Equal(1d, shown.Up.Length, s_close.Angle);
            Assert.Equal((1d - t) * Math.PI, Vector3d.VectorAngle(shown.Up, -near.Up), s_close.Angle);
        });

    [Fact]
    public void LensOfAnotherKindTakesOverOnceTheMoveLeavesItsStart()
        => s_pose.Select(s_pose, s_unlike, Gen.Int[1, 1000]).Sample(static (start, end, lenses, step) =>
            Assert.Equal(lenses.Far, LensAt(start, end, lenses.Near, lenses.Far, step / 1000d)));

    private static CameraLens LensAt(CameraPose start, CameraPose end, CameraLens near, CameraLens far, double t)
        => (start with { Lens = near }).Toward(end with { Lens = far }, t).ThrowIfFail().Lens;

    private static double Apart(CameraLens near, CameraLens far)
        => near.Switch(
            far,
            parallel: static (other, a) => Math.Abs(a.Extent - Assert.IsType<CameraLens.Parallel>(other).Extent),
            perspective: static (other, a) => Math.Abs((a.Angle - Assert.IsType<CameraLens.Perspective>(other).Angle).Radians.ToDouble()),
            twoPoint: static (other, a) => Assert.IsType<CameraLens.TwoPoint>(other) switch {
                var b => Math.Abs((a.Angle - b.Angle).Radians.ToDouble()) + Vector3d.VectorAngle(a.Up, b.Up),
            });

    // --- [GENERATORS]

    private static readonly Tolerances s_close = Tolerances.Validated(1e-6, 0.01, 1e-6).ThrowIfFail();

    private static readonly Gen<UnitsNet.Angle> s_opening = Gen.Int[20_000, 60_000].Select(static steps => UnitsNet.Angle.FromRadians(Quantities.Exact(steps * RhinoMath.DefaultAngleTolerance / 1000d)));

    private static readonly Gen<CameraLens.Parallel> s_parallel = ModelGrid.Size.Select(static extent => new CameraLens.Parallel(extent));

    private static readonly Gen<CameraLens.Perspective> s_perspective = s_opening.Select(static angle => new CameraLens.Perspective(angle));

    private static readonly Gen<CameraLens.TwoPoint> s_twoPoint = s_opening.Select(ModelGrid.Turn, static (angle, turn) => new CameraLens.TwoPoint(angle, turn.Axis / turn.Axis.Length));

    private static readonly Gen<CameraLens> s_lens = Gen.OneOf(
        s_parallel.Select(static lens => (CameraLens)lens),
        s_perspective.Select(static lens => (CameraLens)lens),
        s_twoPoint.Select(static lens => (CameraLens)lens));

    private static readonly Gen<(CameraLens Near, CameraLens Far)> s_alike = Gen.OneOf(
        s_parallel.Select(s_parallel, static (near, far) => ((CameraLens)near, (CameraLens)far)),
        s_perspective.Select(s_perspective, static (near, far) => ((CameraLens)near, (CameraLens)far)),
        s_twoPoint.Select(s_twoPoint, static (near, far) => ((CameraLens)near, (CameraLens)far)));

    private static readonly Gen<(CameraLens Near, CameraLens Far)> s_unlike = s_lens.Select(s_lens).Where(static lenses => lenses.Item1.GetType() != lenses.Item2.GetType());

    private static readonly Gen<(double Before, double After)> s_step =
        from after in Gen.OneOf(ModelGrid.Fraction, Gen.Const(1d))
        from step in Gen.Int[1, 50]
        select (double.Max(after - (step / 1000d), 0d), after);

    private static readonly Gen<CameraPose> s_pose =
        from origin in ModelGrid.Point
        from turn in ModelGrid.Turn
        from distance in ModelGrid.Size
        from lens in s_lens
        let rotation = Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin)
        let frame = new Plane(origin, rotation * Vector3d.XAxis, rotation * Vector3d.YAxis)
        select new CameraPose(frame, frame.Origin - (distance * frame.ZAxis), lens);
}
