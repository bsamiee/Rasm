using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PointFitTests {
    [Fact]
    public void ThreeCollinearPointsCannotDetermineAPlane() => _ = Expect.FailedReason(PointFit.Planar.Fitted([Point3d.Origin, new(1, 0, 0), new(2, 0, 0)]), RhinoReason.Declined);

    [Fact]
    public void APointOffTheLineDeterminesTheNormalEvenAfterRepeatedAndCollinearSamples() {
        (RecognizedSurface shape, double deviation) = PointFit.Planar.Fitted([new(1, 2, 3), new(1, 2, 3), new(2, 2, 4), new(3, 2, 5), new(1, 5, 3)]).ThrowIfFail();
        Plane plane = Assert.IsType<RecognizedSurface.Planar>(shape).Value;
        Assert.Equal(0d, deviation, RhinoMath.ZeroTolerance);
        Assert.Equal(0d, plane.DistanceTo(new Point3d(4, -1, 6)), RhinoMath.ZeroTolerance);
        Assert.Equal(double.Sqrt(0.5d), double.Abs(plane.Normal.Z), RhinoMath.SqrtEpsilon);
    }
}
