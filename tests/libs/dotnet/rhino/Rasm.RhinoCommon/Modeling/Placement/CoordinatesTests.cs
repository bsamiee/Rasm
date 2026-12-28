using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling.Placement;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CoordinatesTests {
    [Fact]
    public void SignedDistancesFollowTheOrientedBoxFaces()
        => ModelGrid.Frame.Sample(static plane => {
            ScalarField field = new Box(plane, new Interval(-2, 5), new Interval(1, 7), new Interval(-3, 2)).ToField().ThrowIfFail();
            Assert.Equal(-2d, field.Distance(plane.PointAt(0, 4, 0).ToVector3D()), ModelGrid.Model.Absolute);
            Assert.Equal(0d, field.Distance(plane.PointAt(5, 4, 0).ToVector3D()), ModelGrid.Model.Absolute);
            Assert.Equal(5d, field.Distance(plane.PointAt(8, 11, 0).ToVector3D()), ModelGrid.Model.Absolute);
        });
}
