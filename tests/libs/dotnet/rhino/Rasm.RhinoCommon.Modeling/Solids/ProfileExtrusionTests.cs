using CsCheck;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ProfileExtrusionTests {
    [Fact]
    public Task AProfileHoleStaysOpenThroughEitherSignedExtrusion()
        => Gen.Int[1, 10].Select(Gen.Bool).SampleAsync(static async (rise, negative) => {
            Plane plane = new(new Point3d(6, -4, 7), Vector3d.YAxis, Vector3d.ZAxis);
            using PolylineCurve outer = new(new Rectangle3d(plane, new Interval(0, 4), new Interval(0, 3)).ToPolyline());
            using PolylineCurve inner = new(new Rectangle3d(plane, new Interval(2, 3), new Interval(0.5, 2.5)).ToPolyline());
            double height = negative ? -rise : rise;
            using Extrusion extruded = await RhinoHost.RunAsync(new ProfileExtrusion(plane, height) { Nested = true }
                .Single(ModelGrid.Model, [outer, inner]));
            using Brep solid = extruded.ToBrep();
            Assert.NotNull(solid);
            BoundingBox bounds = solid.GetBoundingBox(accurate: true);
            Assert.True(solid.IsSolid);
            Assert.Equal(10d * rise, solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
            Assert.Equal(plane.Origin.X + height / 2d, bounds.Center.X, ModelGrid.Model.Absolute);
            Assert.Equal(rise, bounds.Diagonal.X, ModelGrid.Model.Absolute);
            Assert.False(solid.IsPointInside(plane.PointAt(2.5d, 1.5d, height / 2d), ModelGrid.Model.Absolute, strictlyIn: true));
            Assert.True(solid.IsPointInside(plane.PointAt(0.5d, 1.5d, height / 2d), ModelGrid.Model.Absolute, strictlyIn: true));
        }, iter: 24);
}
