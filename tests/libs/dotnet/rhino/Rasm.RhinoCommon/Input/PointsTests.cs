using Rasm.RhinoCommon.Input;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PointsTests {
    [Fact]
    public Task AFaceInsideAMirroredBlockIsFoundInTheModelWithItsNormalOutward()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => IO.lift(() => {
            using Brep box = new Box(Plane.WorldXY, new Interval(0, 1), new Interval(0, 1), new Interval(0, 1)).ToBrep();
            int definition = doc.InstanceDefinitions.Add("Unit", "", Point3d.Origin, box);
            Guid placed = doc.Objects.AddInstanceObject(definition, Transform.Translation(10, 0, 0) * Transform.Mirror(Plane.WorldYZ));
            using ObjRef reference = new(doc, placed);
            FaceHit hit = Assert.Single(FaceHit.Of(reference, new Point3d(9, 0.5, 0.5), doc.ModelAbsoluteTolerance).ToSeq());
            Assert.Equal((placed, Assert.Single(doc.InstanceDefinitions[definition].GetObjects()).Id), (hit.Object.Id, hit.Piece.Object.Id));
            Assert.Equal(ComponentIndexType.BrepFace, hit.Face.ComponentIndexType);
            Assert.True(hit.At.EpsilonEquals(new Point3d(9, 0.5, 0.5), RhinoMath.ZeroTolerance));
            Assert.True(hit.Frame.Normal.EpsilonEquals(-Vector3d.XAxis, RhinoMath.ZeroTolerance));
        })));
}
