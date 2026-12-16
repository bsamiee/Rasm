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
            Assert.InRange(at.Frame.Origin.DistanceTo(expected), 0d, s_close.Absolute);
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
            pose.Write(camera).ThrowIfFail();
            return (camera.IsTwoPointPerspectiveProjection, camera.CameraLocation, camera.TargetPoint);
        }).OnMainThread);

        Assert.True(twoPoint);
        Assert.InRange(location.DistanceTo(eye), 0d, s_close.Absolute);
        Assert.InRange(aimed.DistanceTo(target), 0d, s_close.Absolute);
    }

    [Theory]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [InlineData(4, new[] { 0, 1, 2, 6 }, new[] { 0d, 0.25, 0.5, 1d })]
    [InlineData(4, new[] { 0, 4 }, new[] { 0d, 1d })]
    [InlineData(0, new[] { 3 }, new[] { 1d })]
    public async Task MoveHandsItsCurveEachTicksShareOfTheSpanAndEndsWhereTheCurveIsAtOne(int span, int[] ticks, double[] asked) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Atom<Seq<double>> shares = Atom(Seq<double>());
        Vector3d offset = new(10, -4, 3);
        (CameraPose opening, Point3d eye, Point3d targetPoint) = await RhinoHost.RunAsync((
            from view in use(IO.lift(() => doc.Views.Add(nameof(MotionTests), DefinedViewportProjection.Perspective, new Rectangle(0, 0, 300, 200), floating: true)), static held => held.Close())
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
            from completed in handle.Completed
            select (start, view.ActiveViewport.CameraLocation, view.ActiveViewport.CameraTarget)).OnMainThread);

        Assert.Equal(asked, shares.Value);
        Assert.InRange(eye.DistanceTo(opening.Frame.Origin + offset / 2d), 0d, s_close.Absolute);
        Assert.InRange(targetPoint.DistanceTo(opening.Target + offset / 2d), 0d, s_close.Absolute);
    }

    private static CameraPose Moved(CameraPose pose, Vector3d offset) {
        Plane frame = pose.Frame;
        frame.Translate(offset);
        return pose with { Frame = frame, Target = pose.Target + offset };
    }

    [Fact]
    public void TwoPointUpTurningToItsOppositeStaysUnitAndClosesTheHalfTurnEvenly()
        => s_pose.Select(s_pose, s_twoPoint, ModelGrid.Fraction).Sample(static (start, end, near, t) => {
            CameraLens.TwoPoint shown = Assert.IsType<CameraLens.TwoPoint>((start with { Lens = near }).Toward(end with { Lens = near with { Up = -near.Up } })(t).ThrowIfFail().Lens);
            Assert.Equal(1d, shown.Up.Length, s_close.Angle);
            Assert.Equal((1d - t) * Math.PI, Vector3d.VectorAngle(shown.Up, -near.Up), s_close.Angle);
        });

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
