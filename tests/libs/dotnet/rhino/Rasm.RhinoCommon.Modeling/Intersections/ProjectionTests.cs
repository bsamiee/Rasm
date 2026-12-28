using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ProjectionTests {
    [Fact]
    public async Task ProjectingNoPointsReturnsNoHitsForEveryTarget() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using Brep brep = surface.ToBrep();
        Assert.NotNull(brep);
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        Projection[] targets = [
            new(Seq(mesh)) { Along = -Vector3d.ZAxis },
            new(Seq(brep)) { Along = -Vector3d.ZAxis },
            new(Assert.Single(brep.Faces)) { Along = -Vector3d.ZAxis },
            new(Assert.Single(brep.Faces)),
            new(Seq(mesh)),
            new(Seq(brep)),
            new(Plane.WorldXY),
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
        using Brep brep = surface.ToBrep();
        Assert.NotNull(brep);
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        using LineCurve line = new(new Point3d(2, 3, 1), new Point3d(6, 7, 1));
        Vector3d direction = new(0d, 0d, z);
        Projection target = new(ontoMesh ? Seq(mesh) : (ProjectionTarget)Seq(brep)) { Along = direction };
        _ = await Expect.FailReasonAsync(target.Points(ModelGrid.Model, []), RhinoReason.Invalid);
        _ = await Expect.FailReasonAsync(Scopes.Acquired(target.Run(ModelGrid.Model, [line])).Map(unit).Bracket(), RhinoReason.Invalid);
    }

    [Fact]
    public async Task AParallelProjectionReportsBothThePlaneAndTheDirection() {
        Plane plane = new(new Point3d(5d, 2d, 9d), Vector3d.ZAxis);
        Vector3d direction = new(2d, -1d, 0d);
        Projection target = new(plane) { Along = direction };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(target.Points(ModelGrid.Model, [new Point3d(1d, 2d, 3d)]), RhinoReason.Invalid);
        Assert.Equal((plane, Some(direction)), Assert.IsType<(Plane, Option<Vector3d>)>(fault.Subject));
    }

    [Theory]
    [InlineData(double.NaN)]
    [InlineData(Rhino.RhinoMath.UnsetValue)]
    [InlineData(0.75d * double.MaxValue)]
    public async Task APlaneProjectionCannotReturnAnInvalidPoint(double height) {
        Projection target = new(Plane.WorldXY) { Along = new Vector3d(2d, 0d, -1d) };
        Seq<Point3d> points = [new(1d, 2d, 3d), new(0d, 1d, height)];
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(target.Points(ModelGrid.Model, points), RhinoReason.Invalid);
        Assert.Equal(Some(1), fault.Index);
    }

    [Fact]
    public Task ObliquePlaneProjectionPreservesOrderAndMovesAlongTheSpecifiedDirection()
        => ModelGrid.Point.Select(ModelGrid.Coordinate, ModelGrid.Size).SampleAsync(static async (origin, height, step) => {
            Seq<Point3d> points = [new(origin.X, origin.Y, height + step), new(origin.X + step, origin.Y - step, height - 2 * step)];
            Plane plane = new(new Point3d(0, 0, height), Vector3d.ZAxis);
            Seq<(Point3d Point, int Source)> projected = await RhinoHost.RunAsync(
                new Projection(plane) { Along = new Vector3d(3, -2, -1) }.Points(ModelGrid.Model, points));
            Assert.Collection(projected,
                first => {
                    Assert.Equal(0, first.Source);
                    RhinoHost.PointsClose(new Point3d(origin.X + 3 * step, origin.Y - 2 * step, height), first.Point, ModelGrid.Model.Absolute);
                },
                second => {
                    Assert.Equal(1, second.Source);
                    RhinoHost.PointsClose(new Point3d(origin.X - 5 * step, origin.Y + 3 * step, height), second.Point, ModelGrid.Model.Absolute);
                });
        });

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ProjectedPointsRetainSourceIndicesWhenAProjectionMisses(bool ontoMesh) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using Brep brep = surface.ToBrep();
        Assert.NotNull(brep);
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        Projection target = new(ontoMesh ? Seq(mesh) : (ProjectionTarget)Seq(brep)) { Along = -Vector3d.ZAxis };
        Seq<(Point3d Point, int Source)> hits = await RhinoHost.RunAsync(target.Points(ModelGrid.Model, [new Point3d(2, 3, 9), new Point3d(20, 14, 9), new Point3d(6, 7, 18)]));
        Assert.Collection(hits.OrderBy(static hit => hit.Source),
            static first => {
                Assert.Equal(0, first.Source);
                RhinoHost.PointsClose(new Point3d(2, 3, 0), first.Point, ModelGrid.Model.Absolute);
            },
            static third => {
                Assert.Equal(2, third.Source);
                RhinoHost.PointsClose(new Point3d(6, 7, 0), third.Point, ModelGrid.Model.Absolute);
            });
    }

    [Fact]
    public async Task APointFartherThanTheToleranceIsPulledToTheNearestOfTwoFaces() {
        using PlaneSurface low = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using PlaneSurface high = new(new Plane(new Point3d(0, 0, 12), Vector3d.ZAxis), new Interval(0, 10), new Interval(0, 8));
        using Brep floor = low.ToBrep();
        using Brep ceiling = high.ToBrep();
        Seq<(Point3d Point, int Source)> pulled = await RhinoHost.RunAsync(
            new Projection(Seq(ceiling, floor)).Points(ModelGrid.Model, [new Point3d(2, 3, 5), new Point3d(14, 3, 11)]));
        Assert.Collection(pulled,
            static first => RhinoHost.PointsClose(new Point3d(2, 3, 0), first.Point, ModelGrid.Model.Absolute),
            static second => RhinoHost.PointsClose(new Point3d(10, 3, 12), second.Point, ModelGrid.Model.Absolute));
    }
}
