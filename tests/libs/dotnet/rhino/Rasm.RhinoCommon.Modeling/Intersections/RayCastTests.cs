using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RayCastTests {
    [Fact]
    public async Task RayReflectsOffAMeshFaceOntoASurfaceAtTheNearestHit() {
        using Mesh floor = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(-50, 50), new Interval(-50, 50), 1, 1);
        using Mesh lower = Mesh.CreateFromPlane(new Plane(new Point3d(0, 0, -1), Vector3d.ZAxis), new Interval(-50, 50), new Interval(-50, 50), 1, 1);
        using Mesh upper = Mesh.CreateFromPlane(new Plane(new Point3d(0, 0, 5.25), Vector3d.ZAxis), new Interval(-4, 4), new Interval(-4, 4), 1, 1);
        using PlaneSurface ceiling = new(new Plane(new Point3d(0, 0, 5), Vector3d.ZAxis), new Interval(-50, 50), new Interval(-50, 50));
        Ray3d falling = new(new Point3d(0, 0, 4), new Vector3d(1, 0, -1));
        Ray3d miss = new(new Point3d(64, 0, 4), Vector3d.ZAxis);
        Ray3d rising = new(new Point3d(0, 0, 4), new Vector3d(-1, 0, 1));
        RayCast cast = new(IterableNE.create(falling, miss, rising)) { Reflections = 2 };
        Seq<Seq<RayHit>> paths = await RhinoHost.RunAsync(cast.Run(ModelGrid.Model, [lower, ceiling, floor, upper, floor]));
        Assert.Equal(3, paths.Count);
        Assert.Empty(paths[1]);
        Assert.Collection(paths[0],
            static first => {
                Assert.Equal(2, first.Target);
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
