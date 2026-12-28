using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CurveProjectionTests {
    [Fact]
    public async Task ProjectingNoPointsReturnsNoHitsForEveryTarget() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using Brep brep = Assert.IsType<Brep>(surface.ToBrep());
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        CurveProjection[] targets = [
            new(Seq(mesh)) { Along = -Vector3d.ZAxis }, new(Seq(brep)) { Along = -Vector3d.ZAxis }, new(Assert.Single(brep.Faces)), new(Seq(mesh)), new(Plane.WorldXY),
        ];
        await Assert.AllAsync(targets, static async target => Assert.Empty(await RhinoHost.RunAsync(target.Points(ModelGrid.Model, []))));
    }

    [Theory]
    [InlineData(false, 0d)]
    [InlineData(true, 0d)]
    [InlineData(false, double.NaN)]
    [InlineData(true, double.NaN)]
    public async Task InvalidDirectionsCannotPassAsEmptyPointOrCurveProjections(bool ontoMesh, double z) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using Brep brep = Assert.IsType<Brep>(surface.ToBrep());
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        using LineCurve line = new(new Point3d(2, 3, 1), new Point3d(6, 7, 1));
        CurveProjection target = new(ontoMesh ? Seq(mesh) : (Operand)Seq(brep)) { Along = new Vector3d(0d, 0d, z) };
        _ = await Expect.FailReasonAsync(target.Points(ModelGrid.Model, []), RhinoReason.Invalid);
        _ = await Expect.FailReasonAsync(Scopes.Acquired(target.Run(ModelGrid.Model, [line])).Map(unit).Bracket(), RhinoReason.Invalid);
    }

    [Fact]
    public async Task AParallelProjectionReportsBothThePlaneAndTheDirection() {
        Plane plane = new(new Point3d(5, 2, 9), Vector3d.ZAxis);
        Vector3d direction = new(2, -1, 0);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new CurveProjection(plane) { Along = direction }.Points(ModelGrid.Model, [new Point3d(1, 2, 3)]), RhinoReason.Invalid);
        Assert.Equal((plane, Some(direction)), Assert.IsType<(Plane, Option<Vector3d>)>(fault.Subject));
    }

    [Theory]
    [InlineData(double.NaN)]
    [InlineData(RhinoMath.UnsetValue)]
    [InlineData(0.75d * double.MaxValue)]
    public async Task APlaneProjectionCannotReturnAnInvalidPoint(double height) {
        CurveProjection target = new(Plane.WorldXY) { Along = new Vector3d(2d, 0d, -1d) };
        Seq<Point3d> points = [new(1d, 2d, 3d), new(0d, 1d, height)];
        Assert.Equal(Some(1), (await Expect.FailReasonAsync(target.Points(ModelGrid.Model, points), RhinoReason.Invalid)).Index);
    }

    [Fact]
    public Task ObliquePlaneProjectionPreservesOrderAndMovesAlongTheSpecifiedDirection()
        => ModelGrid.Point.Select(ModelGrid.Coordinate, ModelGrid.Size).SampleAsync(static async (origin, height, step) => {
            CurveProjection target = new(new Plane(new Point3d(0, 0, height), Vector3d.ZAxis)) { Along = new Vector3d(3, -2, -1) };
            Seq<(Point3d Point, int Source)> projected = await RhinoHost.RunAsync(target.Points(ModelGrid.Model,
                [new Point3d(origin.X, origin.Y, height + step), new Point3d(origin.X + step, origin.Y - step, height - 2 * step)]));
            Assert.Equal(Seq(0, 1), projected.Map(static row => row.Source));
            RhinoHost.PointsClose(new Point3d(origin.X + 3 * step, origin.Y - 2 * step, height), projected[0].Point, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(origin.X - 5 * step, origin.Y + 3 * step, height), projected[1].Point, ModelGrid.Model.Absolute);
        });

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ProjectedPointsRetainSourceIndicesWhenAProjectionMisses(bool ontoMesh) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using Brep brep = Assert.IsType<Brep>(surface.ToBrep());
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        CurveProjection target = new(ontoMesh ? Seq(mesh) : (Operand)Seq(brep)) { Along = -Vector3d.ZAxis };
        Seq<(Point3d Point, int Source)> hits = await RhinoHost.RunAsync(target.Points(ModelGrid.Model, [new Point3d(2, 3, 9), new Point3d(20, 14, 9), new Point3d(6, 7, 18)]));
        Assert.Equal([0, 2], hits.Select(static hit => hit.Source).Order());
        Assert.All(hits, static hit => RhinoHost.PointsClose(hit.Source is 0 ? new Point3d(2, 3, 0) : new Point3d(6, 7, 0), hit.Point, ModelGrid.Model.Absolute));
    }

    [Fact]
    public async Task APointFartherThanTheToleranceIsPulledToTheNearestOfTwoFaces() {
        using PlaneSurface low = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using PlaneSurface high = new(new Plane(new Point3d(0, 0, 12), Vector3d.ZAxis), new Interval(0, 10), new Interval(0, 8));
        using Brep floor = Assert.IsType<Brep>(low.ToBrep());
        using Brep ceiling = Assert.IsType<Brep>(high.ToBrep());
        Seq<(Point3d Point, int Source)> pulled = await RhinoHost.RunAsync(
            new CurveProjection(Seq(ceiling, floor)).Points(ModelGrid.Model, [new Point3d(2, 3, 5), new Point3d(14, 3, 11)]));
        Assert.Collection(pulled,
            static first => RhinoHost.PointsClose(new Point3d(2, 3, 0), first.Point, ModelGrid.Model.Absolute),
            static second => RhinoHost.PointsClose(new Point3d(10, 3, 12), second.Point, ModelGrid.Model.Absolute));
    }
}
