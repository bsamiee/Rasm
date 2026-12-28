using Rasm.RhinoCommon.PlugIns.Input;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.PlugIns.Tests.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PointsTests {
    [Fact]
    public Task APreviouslySampledFaceRejectsAnUnsetPointerAndAcceptsTheToleranceBoundary()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => IO.lift(() => {
            using PlaneSurface surface = new(Plane.WorldXY, new Interval(-1, 1), new Interval(-1, 1));
            using ObjRef reference = new(doc, doc.Objects.AddSurface(surface));
            double tolerance = doc.ModelAbsoluteTolerance;
            FaceHit hit = Assert.Single(FaceHit.Of(reference, Point3d.Origin, tolerance).ToSeq());
            Point3d edge = new(tolerance, 0, 0);
            FaceHit landed = Assert.Single(hit.Landed(edge, tolerance).ToSeq());
            Assert.Equal((edge, edge), (landed.At, Assert.Single(landed.Plane.ToSeq()).Origin));
            Assert.True(hit.Landed(new Point3d(2 * tolerance, 0, 0), tolerance).IsNone);
            Assert.True(hit.Landed(Point3d.Unset, tolerance).IsNone);
        })));
}
