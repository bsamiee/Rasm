using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SurfacePointTests {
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
