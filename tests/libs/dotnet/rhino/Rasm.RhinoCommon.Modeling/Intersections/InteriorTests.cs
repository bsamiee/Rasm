using CsCheck;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InteriorTests {
    [Fact]
    public void DistanceIsZeroOnTheBoundaryAloneWhateverBoundsTheInterior()
        => ModelGrid.Frame.Select(Gen.OneOf(0d, 0.1, 0.5, 1d, 2d, 1000d), Gen.Bool).Sample(static (placement, multiple, inside) => {
            using Brep solid = new Box(placement, new Interval(-8, 8), new Interval(-6, 6), new Interval(-4, 4)).ToBrep();
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(-8, -6, -4, 8, 6, 4), 1, 1, 1);
            Assert.NotNull(solid);
            Assert.NotNull(mesh);
            using Curve outline = new Rectangle3d(placement, new Interval(-8, 8), new Interval(-6, 6)).ToNurbsCurve();
            double x = 8d + (inside ? -multiple : multiple) * ModelGrid.Model.Absolute;
            Point3d world = placement.PointAt(x, 1d);
            double planar = double.Max(double.Abs(x) - 8d, -5d);
            double spatial = double.Max(planar, -4d);
            Assert.Equal(spatial, Interior.Solid.Validated(solid).ThrowIfFail().Distance(ModelGrid.Model, world).ThrowIfFail(), RhinoMath.ZeroTolerance);
            Assert.Equal(spatial, Interior.Closed.Validated(mesh).ThrowIfFail().Distance(ModelGrid.Model, new Point3d(x, 1, 0)).ThrowIfFail(), RhinoMath.ZeroTolerance);
            Assert.Equal(planar, Interior.Planar.Validated(outline, placement).ThrowIfFail().Distance(ModelGrid.Model, world).ThrowIfFail(), RhinoMath.ZeroTolerance);
        });

    [Fact]
    public void AValidatedInteriorFollowsItsGeometryThroughATranslation() {
        BoundingBox bounds = new(0, 0, 0, 2, 4, 6);
        using Brep solid = new Box(bounds).ToBrep();
        Assert.NotNull(solid);
        using Mesh mesh = Mesh.CreateFromBox(bounds, 1, 1, 1);
        Assert.NotNull(mesh);
        Interior[] interiors = [Interior.Solid.Validated(solid).ThrowIfFail(), Interior.Closed.Validated(mesh).ThrowIfFail()];
        Vector3d move = new(10, 0, 0);
        Assert.True(solid.Translate(move));
        Assert.True(mesh.Translate(move));
        Assert.All(interiors, interior => {
            Assert.Equal(PointContainment.Inside, interior.Contains(ModelGrid.Model, bounds.Center + move).ThrowIfFail());
            Assert.Equal(-1d, interior.Distance(ModelGrid.Model, bounds.Center + move).ThrowIfFail(), RhinoMath.ZeroTolerance);
        });
    }
}
