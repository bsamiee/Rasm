using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ProjectionTests {
    [Theory]
    [InlineData(0d)]
    [InlineData(double.NaN)]
    public async Task ADirectionWithoutALengthCannotPassAsAnEmptyProjection(double z) {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        using LineCurve line = new(new Point3d(2, 3, 1), new Point3d(6, 7, 1));
        Projection target = new(Seq(mesh)) { Along = new Vector3d(0d, 0d, z) };
        _ = await Expect.FailReasonAsync(target.Points(ModelGrid.Model, []), RhinoReason.Invalid);
        _ = await Expect.FailReasonAsync(Scopes.Acquired(target.Run(ModelGrid.Model, [line])).Map(unit).Bracket(), RhinoReason.Invalid);
    }

    [Fact]
    public async Task ADirectionInThePlaneCannotLeaveItsPointsWhereTheyWere() {
        Projection target = new(Plane.WorldXY) { Along = new Vector3d(2, -1, 0) };
        _ = await Expect.FailReasonAsync(target.Points(ModelGrid.Model, [new Point3d(1, 2, 3)]), RhinoReason.Invalid);
    }

    [Theory]
    [InlineData(double.NaN)]
    [InlineData(0.75d * double.MaxValue)]
    public async Task APlaneProjectionCannotReturnAnInvalidPoint(double height) {
        Projection target = new(Plane.WorldXY) { Along = new Vector3d(2d, 0d, -1d) };
        Seq<Point3d> points = [new(1d, 2d, 3d), new(0d, 1d, height)];
        Assert.Equal(Some(1), (await Expect.FailReasonAsync(target.Points(ModelGrid.Model, points), RhinoReason.Invalid)).Index);
    }

    [Fact]
    public async Task ObliquePlaneProjectionPreservesOrderAndMovesAlongTheSpecifiedDirection() {
        Projection target = new(new Plane(new Point3d(0, 0, 5), Vector3d.ZAxis)) { Along = new Vector3d(3, -2, -1) };
        Seq<(Point3d Point, int Source)> projected = await RhinoHost.RunAsync(target.Points(ModelGrid.Model, [new Point3d(1, 2, 7), new Point3d(3, 0, 1)]));
        Assert.Equal(Seq(0, 1), projected.Map(static row => row.Source));
        Assert.Collection(projected,
            static above => RhinoHost.PointsClose(new Point3d(7, -2, 5), above.Point, ModelGrid.Model.Absolute),
            static below => RhinoHost.PointsClose(new Point3d(-9, 8, 5), below.Point, ModelGrid.Model.Absolute));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ProjectedPointsRetainTheirPositionsWhenOneMissesOrNoneIsGiven(bool ontoMesh) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using Brep brep = surface.ToBrep();
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        Projection target = new(ontoMesh ? Seq(mesh) : (ProjectionTarget)Seq(brep)) { Along = -Vector3d.ZAxis };
        Seq<(Point3d Point, int Source)> hits = await RhinoHost.RunAsync(target.Points(ModelGrid.Model, [new Point3d(2, 3, 9), new Point3d(20, 14, 9), new Point3d(6, 7, 18)]));
        Assert.Equal([0, 2], hits.Select(static hit => hit.Source).Order());
        Assert.All(hits, static hit => RhinoHost.PointsClose(hit.Source is 0 ? new Point3d(2, 3, 0) : new Point3d(6, 7, 0), hit.Point, ModelGrid.Model.Absolute));
        Assert.Empty(await RhinoHost.RunAsync(target.Points(ModelGrid.Model, [])));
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

    [Fact]
    public async Task ACurvePulledOntoTwoTowersFollowsTheNearestFaceAndTheCornersBetweenThem() {
        using Brep near = new BoundingBox(0, 0, 0, 4, 4, 4).ToBrep();
        using Brep far = new BoundingBox(10, 0, 0, 14, 4, 4).ToBrep();
        using LineCurve rising = new(new Point3d(1, -3, 1), new Point3d(13, -3, 3));
        using ProjectedCurves pulled = await RhinoHost.RunAsync(new Projection(Seq(near, far)).Run(ModelGrid.Model, [rising]));
        Assert.Equal([0, 0, 1, 1], pulled.Targets);
        Assert.All(pulled.Values.Zip<Curve, (Point3d Start, Point3d End)>([
            (new(1, 0, 1), new(4, 0, 1.5)), (new(4, 0, 1.5), new(4, 0, 2)), (new(10, 0, 2), new(10, 0, 2.5)), (new(10, 0, 2.5), new(13, 0, 3)),
        ]), static row => {
            RhinoHost.PointsClose(row.Second.Start, row.First.PointAtStart, 2d * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(row.Second.End, row.First.PointAtEnd, 2d * ModelGrid.Model.Absolute);
        });
    }
}
