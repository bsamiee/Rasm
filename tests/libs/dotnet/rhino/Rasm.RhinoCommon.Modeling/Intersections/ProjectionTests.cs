using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ProjectionTests {

    // --- [POINTS]

    [Fact]
    public async Task ProjectingNoPointsReturnsNoHitsForEveryTarget() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using Brep brep = surface.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(brep);
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        Projection[] targets = [
            new Projection.OnMeshes([mesh], -Vector3d.ZAxis),
            new Projection.OnBreps([brep], -Vector3d.ZAxis),
            new Projection.PulledToFace(Assert.Single(brep.Faces)),
            new Projection.PulledToMesh(mesh),
            new Projection.OnPlane(Plane.WorldXY),
        ];
        await Assert.AllAsync(targets, static async target => Assert.Empty(await RhinoHost.RunAsync(target.Points(ModelGrid.Model, []))));
    }

    [Theory]
    [InlineData(false, 0d)]
    [InlineData(true, 0d)]
    [InlineData(false, double.NaN)]
    [InlineData(true, double.NaN)]
    public async Task AProjectionRayRequiresAFiniteNonzeroDirectionEvenWithoutInputPoints(bool ontoMesh, double z) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using Brep brep = surface.ToBrep();
        Assert.NotNull(brep);
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        Vector3d direction = new(0d, 0d, z);
        Projection target = ontoMesh ? new Projection.OnMeshes([mesh], direction) : new Projection.OnBreps([brep], direction);
        _ = await Expect.FailReasonAsync(target.Points(ModelGrid.Model, []), RhinoReason.Invalid);
    }

    [Fact]
    public async Task AParallelProjectionReportsBothThePlaneAndTheDirection() {
        Plane plane = new(new Point3d(5d, 2d, 9d), Vector3d.ZAxis);
        Vector3d direction = new(2d, -1d, 0d);
        Projection target = new Projection.OnPlane(plane) { Along = Some(direction) };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(target.Points(ModelGrid.Model, [new Point3d(1d, 2d, 3d)]), RhinoReason.Invalid);
        Assert.Equal((plane, Some(direction)), Assert.IsType<(Plane, Option<Vector3d>)>(fault.Subject));
    }

    [Theory]
    [InlineData(double.NaN)]
    [InlineData(Rhino.RhinoMath.UnsetValue)]
    [InlineData(0.75d * double.MaxValue)]
    public async Task APlaneProjectionCannotReturnAnInvalidPoint(double height) {
        Projection target = new Projection.OnPlane(Plane.WorldXY) { Along = Some(new Vector3d(2d, 0d, -1d)) };
        Seq<Point3d> points = [new(1d, 2d, 3d), new(0d, 1d, height)];
        _ = await Expect.FailReasonAsync(target.Points(ModelGrid.Model, points), RhinoReason.Invalid);
    }

    [Fact]
    public Task ObliquePlaneProjectionPreservesOrderAndMovesAlongTheSpecifiedDirection()
        => ModelGrid.Point.Select(ModelGrid.Coordinate, ModelGrid.Size).SampleAsync(static async (origin, height, step) => {
            Seq<Point3d> points = [new(origin.X, origin.Y, height + step), new(origin.X + step, origin.Y - step, height - 2 * step)];
            Plane plane = new(new Point3d(0, 0, height), Vector3d.ZAxis);
            Seq<(Point3d Point, int Source)> projected = await RhinoHost.RunAsync(
                new Projection.OnPlane(plane) { Along = Some(new Vector3d(3, -2, -1)) }.Points(ModelGrid.Model, points));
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
        Projection target = ontoMesh ? new Projection.OnMeshes([mesh], -Vector3d.ZAxis) : new Projection.OnBreps([brep], -Vector3d.ZAxis);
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

    // --- [CURVES]

    [Theory]
    [InlineData(false, 0d)]
    [InlineData(true, 0d)]
    [InlineData(false, double.NaN)]
    [InlineData(true, double.NaN)]
    public async Task AnInvalidCurveProjectionDirectionCannotBeReportedAsAMiss(bool ontoMesh, double z) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using Brep brep = surface.ToBrep();
        Assert.NotNull(brep);
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        using LineCurve line = new(new Point3d(2d, 3d, 1d), new Point3d(6d, 7d, 1d));
        Vector3d direction = new(0d, 0d, z);
        Projection target = ontoMesh ? new Projection.OnMeshes([mesh], direction) : new Projection.OnBreps([brep], direction);
        IO<Unit> projected = target.Run(ModelGrid.Model, [line]).Map(static curves => {
            using ProjectedCurves held = curves;
            return unit;
        });
        _ = await Expect.FailReasonAsync(projected, RhinoReason.Invalid);
    }

    // --- [REFLECTIONS]

    [Fact]
    public async Task RayReflectsOffAMeshFaceOntoASurfaceAtTheNearestHit() {
        using Mesh floor = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(-50, 50), new Interval(-50, 50), 1, 1);
        using PlaneSurface ceiling = new(new Plane(new Point3d(0, 0, 5), Vector3d.ZAxis), new Interval(-50, 50), new Interval(-50, 50));
        Ray3d falling = new(new Point3d(0, 0, 4), new Vector3d(1, 0, -1));
        Ray3d miss = new(new Point3d(64, 0, 4), Vector3d.ZAxis);
        Ray3d rising = new(new Point3d(0, 0, 4), new Vector3d(-1, 0, 1));
        RayCast cast = new(IterableNE.create(falling, miss, rising)) { Reflections = 2 };
        Seq<Seq<RayHit>> paths = await RhinoHost.RunAsync(cast.Run(ModelGrid.Model, [floor, ceiling]));
        Assert.Equal(3, paths.Count);
        Assert.Empty(paths[1]);
        Assert.Collection(paths[0],
            static first => {
                Assert.Equal(0, first.Target);
                ComponentIndex face = Assert.Single(first.Component.ToSeq());
                Assert.Equal((ComponentIndexType.MeshFace, 0), (face.ComponentIndexType, face.Index));
                RhinoHost.PointsClose(new Point3d(4, 0, 0), first.Point, ModelGrid.Model.Absolute);
                Assert.Equal(Math.Sqrt(32d), first.Distance, ModelGrid.Model.Absolute);
            },
            static second => {
                Assert.Equal(1, second.Target);
                RhinoHost.PointsClose(new Point3d(9, 0, 5), second.Point, ModelGrid.Model.Absolute);
                Assert.Equal(Math.Sqrt(32d) + Math.Sqrt(50d), second.Distance, ModelGrid.Model.Absolute);
            });
        Assert.Collection(paths[2],
            static first => RhinoHost.PointsClose(new Point3d(-1, 0, 5), first.Point, ModelGrid.Model.Absolute),
            static second => RhinoHost.PointsClose(new Point3d(-6, 0, 0), second.Point, ModelGrid.Model.Absolute));
    }
}
