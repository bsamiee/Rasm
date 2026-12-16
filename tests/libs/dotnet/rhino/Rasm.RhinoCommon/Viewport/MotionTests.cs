using System.Drawing;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MotionTests(Fixtures fixtures) {

    // --- [POSES]

    [Fact]
    public void PosesTurnedApartByLessThanRoundingInterpolateBetweenThem()
        => s_pose.Select(Gen.Int[1, 1000], ModelGrid.Fraction).Sample(static (pose, nudge, t) => {
            Plane turned = pose.Frame;
            turned.Rotate(nudge * 1e-12, pose.Frame.YAxis);
            Assert.True(pose.Toward(pose with { Frame = turned })(t).ThrowIfFail().Matches(pose, s_close));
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
            pose.Write(camera).ThrowIfFail();
            return (camera.IsTwoPointPerspectiveProjection, camera.CameraLocation, camera.TargetPoint);
        }).OnMainThread);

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
        Atom<Seq<double>> shares = Atom(Seq<double>());
        Vector3d offset = new(10, -4, 3);
        (CameraPose opening, CameraPose ended) = await RhinoHost.RunAsync((
            from view in IO.lift(() => doc.Views.Add(nameof(MotionTests), DefinedViewportProjection.Perspective, new Rectangle(0, 0, 300, 200), floating: true))
            let target = new ViewportTarget.Serial(view.RuntimeSerialNumber)
            from start in new CameraSource.Port(target).Read(doc).Map(static read => read.Pose)
            let move = new CameraMove(new ViewportSet.One(target), Moved(start, offset), NodaTime.Duration.FromSeconds(span), share => {
                shares.Swap(held => held.Add(share));
                return share * share / 2d;
            }, new Redraw.Silent()) {
                Clock = TimeProvider.System,
                Frames = Some<Func<Func<NodaTime.Duration, bool>, IO<Unit>>>(tick => IO.lift(() => toSeq(ticks).Iter(at => ignore(tick(NodaTime.Duration.FromSeconds(at)))))),
            }
            from handle in move.Drive(doc)
            from completed in Ended(handle)
            from shown in new CameraSource.Port(target).Read(doc).Map(static read => read.Pose)
            select (start, shown)).OnMainThread);
        Assert.Equal(asked, shares.Value);
        Assert.True(ended.Matches(Moved(opening, offset / 2d), s_close), $"{ended} against {Moved(opening, offset / 2d)}");
    }

    private static IO<Unit> Ended(MotionHandle handle)
        => IO.liftAsync(environment => handle.Completed.RunAsync(environment).AsTask().WaitAsync(TimeSpan.FromSeconds(30), TimeProvider.System, environment.Token))
            .MapFail(static error => error.Is(Errors.TimedOut) ? Error.New("the move never ended", error) : error);

    private static CameraPose Moved(CameraPose pose, Vector3d offset) {
        Plane frame = pose.Frame;
        frame.Translate(offset);
        return pose with { Frame = frame, Target = pose.Target + offset };
    }

    // --- [LENSES]

    [Fact]
    public void TwoPointUpTurningToItsOppositeStaysUnitAndClosesTheHalfTurnEvenly()
        => s_pose.Select(s_pose, s_twoPoint, ModelGrid.Fraction).Sample(static (start, end, near, t) => {
            CameraLens.TwoPoint shown = Assert.IsType<CameraLens.TwoPoint>((start with { Lens = near }).Toward(end with { Lens = near with { Up = -near.Up } })(t).ThrowIfFail().Lens);
            Assert.Equal(1d, shown.Up.Length, s_close.Angle);
            Assert.Equal((1d - t) * Math.PI, Vector3d.VectorAngle(shown.Up, -near.Up), s_close.Angle);
        });

    // --- [GENERATORS]

    private static readonly Tolerances s_close = Tolerances.Validated(1e-6, 0.01, 1e-6).ThrowIfFail();

    private static readonly Gen<double> s_opening = Gen.Int[20_000, 60_000].Select(static steps => steps * RhinoMath.DefaultAngleTolerance / 1000d);

    private static readonly Gen<CameraLens.TwoPoint> s_twoPoint = s_opening.Select(ModelGrid.Turn, static (radians, turn) => new CameraLens.TwoPoint(radians, turn.Axis / turn.Axis.Length));

    private static readonly Gen<CameraPose> s_pose =
        from origin in ModelGrid.Point
        from turn in ModelGrid.Turn
        from distance in ModelGrid.Size
        from radians in s_opening
        let rotation = Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin)
        let frame = new Plane(origin, rotation * Vector3d.XAxis, rotation * Vector3d.YAxis)
        select new CameraPose(frame, frame.Origin - distance * frame.ZAxis, new CameraLens.Perspective(radians));
}
