using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SurfaceReadingTests {
    [Fact]
    public void ThreeCollinearPointsCannotDetermineAPlane() => _ = Expect.FailedReason(RecognizedSurface.Planar([Point3d.Origin, new(1, 0, 0), new(2, 0, 0)]), RhinoReason.Declined);

    [Fact]
    public void APointOffTheLineDeterminesTheNormalEvenAfterRepeatedAndCollinearSamples() {
        (Plane plane, double deviation) = RecognizedSurface.Planar([new(1, 2, 3), new(1, 2, 3), new(2, 2, 4), new(3, 2, 5), new(1, 5, 3)]).ThrowIfFail();
        Assert.Equal(0d, deviation, RhinoMath.ZeroTolerance);
        Assert.Equal(0d, plane.DistanceTo(new Point3d(4, -1, 6)), RhinoMath.ZeroTolerance);
        Assert.Equal(double.Sqrt(0.5d), double.Abs(plane.Normal.Z), RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public void AFaceCannotReportDraftFromASeedOutsideEitherParameterDomain()
        => Gen.Bool.Select(Gen.Bool, Gen.Int[1, 20]).Sample(static (alongU, before, offset) => {
            using Brep solid = new Box(new BoundingBox(-3, -1, 0, 7, 6, 4)).ToBrep();
            Assert.NotNull(solid);
            BrepFace face = solid.Faces[0];
            Interval u = face.Domain(0);
            Interval v = face.Domain(1);
            Interval violated = alongU ? u : v;
            double outside = before ? violated.T0 - offset : violated.T1 + offset;
            Point2d seed = alongU ? new Point2d(outside, v.Mid) : new Point2d(u.Mid, outside);
            _ = Expect.FailedReason(face.DraftPoint(seed, Vector3d.ZAxis, 0d), RhinoReason.OutOfRange);
        }, iter: 16);
}
