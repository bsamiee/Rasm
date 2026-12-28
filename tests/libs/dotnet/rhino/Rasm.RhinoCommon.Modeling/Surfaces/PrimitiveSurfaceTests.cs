using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrimitiveSurfaceTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task EverySideOfAShapeFacesOutOfItsMaterial(bool nurbs) {
        Seq<(GeometricPrimitive Shape, int Sides)> rows = [
            (new Box(Plane.WorldXY, new Interval(1d, 7d), new Interval(-2d, 3d), new Interval(4d, 9d)), 6),
            (new Revolution(new TruncatedCone(Plane.WorldXY, 400d, 100d, 80d)) { Angles = new(0d, double.Pi), Wall = new(0d, 14d) }, 6),
            (new Revolution(new Sphere(Plane.WorldXY, 40d)) { Angles = new(0d, 1d), Wall = new(-40d, 0d) }, 3),
        ];
        await Assert.AllAsync(rows, async row => {
            using Shapes<Surface> sides = await RhinoHost.RunAsync(new PrimitiveSurface { Nurbs = nurbs }.Run(ModelGrid.Model, row.Shape));
            using Brep solid = await RhinoHost.RunAsync(new PrimitiveBrep().Run(ModelGrid.Model, row.Shape));
            Assert.Equal(row.Sides, sides.Values.Count);
            Assert.All(sides.Values, side => {
                (double u, double v) = (side.Domain(0).Mid, side.Domain(1).Mid);
                Vector3d step = side.NormalAt(u, v);
                Assert.False(solid.IsPointInside(side.PointAt(u, v) + step, ModelGrid.Model.Absolute, strictlyIn: true));
                Assert.True(solid.IsPointInside(side.PointAt(u, v) - step, ModelGrid.Model.Absolute, strictlyIn: true));
            });
        });
    }
}
