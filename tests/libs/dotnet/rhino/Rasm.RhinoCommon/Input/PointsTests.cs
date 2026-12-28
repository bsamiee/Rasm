using Rasm.RhinoCommon.Input;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Input;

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

    [Fact]
    public Task AFaceInsideAMirroredBlockIsFoundInTheModelWithItsNormalOutward()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => IO.lift(() => {
            using Brep box = new Box(Plane.WorldXY, new Interval(0, 1), new Interval(0, 1), new Interval(0, 1)).ToBrep();
            int definition = doc.InstanceDefinitions.Add("Unit", "", Point3d.Origin, box);
            Guid placed = doc.Objects.AddInstanceObject(definition, Transform.Translation(10, 0, 0) * Transform.Mirror(Plane.WorldYZ));
            using ObjRef reference = new(doc, placed);
            FaceHit hit = Assert.Single(FaceHit.Of(reference, new Point3d(9, 0.5, 0.5), doc.ModelAbsoluteTolerance).ToSeq());
            Assert.Equal(placed, hit.Object.Id);
            Assert.Equal(Assert.Single(doc.InstanceDefinitions[definition].GetObjects()).Id, hit.Piece.Object.Id);
            Assert.Equal(ComponentIndexType.BrepFace, hit.Face.ComponentIndexType);
            Assert.True(hit.At.EpsilonEquals(new Point3d(9, 0.5, 0.5), RhinoMath.ZeroTolerance));
            Assert.True(hit.Frame.Normal.EpsilonEquals(-Vector3d.XAxis, RhinoMath.ZeroTolerance));
        })));
}
