using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ShapeCrossingTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task APlaneCrossingATrimmedFaceStopsAtBothSidesOfTheHoleInEitherOperandOrder(bool reverse) {
        using ArcCurve outer = new(new Circle(Plane.WorldXY, 5d));
        using ArcCurve hole = new(new Circle(Plane.WorldXY, 2d));
        using Brep annulus = Assert.Single(Brep.CreatePlanarBreps([outer, hole], ModelGrid.Model.Absolute));
        using PlaneSurface cutter = new(Plane.WorldYZ, new Interval(-8, 8), new Interval(-3, 3));
        BrepFace face = Assert.Single(annulus.Faces);
        ShapeCrossing crossing = new(reverse ? face : cutter);
        using CrossingShapes result = await RhinoHost.RunAsync(crossing.Run(ModelGrid.Model, reverse ? cutter : face));
        Assert.Collection(result.Values.OrderBy(static curve => curve.GetBoundingBox(accurate: true).Min.Y),
            static negative => {
                Assert.Equal(3d, negative.GetLength(), ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(0, -3.5, 0), negative.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);
            },
            static positive => {
                Assert.Equal(3d, positive.GetLength(), ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(0, 3.5, 0), positive.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);
            });
    }
}
