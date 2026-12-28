using CsCheck;
using Rasm.Geometry.Fields;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GeometryFieldsTests {
    [Fact]
    public void SignedDistancesFollowTheOrientedBoxFaces()
        => ModelGrid.Frame.Sample(static plane => {
            ScalarField field = GeometryFields.Solid(new Box(plane, new Interval(-2, 5), new Interval(1, 7), new Interval(-3, 2))).ThrowIfFail();
            Assert.Equal(-2d, field.Distance(plane.PointAt(0, 4, 0).ToVector3D()), ModelGrid.Model.Absolute);
            Assert.Equal(0d, field.Distance(plane.PointAt(5, 4, 0).ToVector3D()), ModelGrid.Model.Absolute);
            Assert.Equal(5d, field.Distance(plane.PointAt(8, 11, 0).ToVector3D()), ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task CurveDistanceUsesTheClosestPointIncludingPastTheEndpoint() {
        using LineCurve line = new(new Point3d(1, 3, 5), new Point3d(9, 3, 5));
        (double before, double past, double on) = await RhinoHost.RunAsync(GeometryFields.Distance(line, static field =>
            IO.pure((field.Distance(new(4, 0, 1)), field.Distance(new(21, 0, 1)), field.Distance(new(7, 3, 5))))));
        Assert.Equal(5d, before, ModelGrid.Model.Absolute);
        Assert.Equal(13d, past, ModelGrid.Model.Absolute);
        Assert.Equal(0d, on, ModelGrid.Model.Absolute);
    }
}
