using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FaceExtrusionTests {
    [Theory]
    [InlineData(-5)]
    [InlineData(5)]
    public async Task OneFaceOfASolidExtrudesIntoABodyOfItsOwnThatFacesOut(int rise) {
        using Brep box = new BoundingBox(0, 0, 0, 4, 3, 2).ToBrep();
        Assert.NotNull(box);
        BrepFace top = box.Faces.Single(static face => face.GetBoundingBox(accurate: true).Min.Z is 2d);
        BrepFace bottom = box.Faces.Single(static face => face.GetBoundingBox(accurate: true).Max.Z is 0d);
        using Brep sheet = top.DuplicateFace(duplicateMeshes: false);
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, rise));
        FaceExtrusion.Along extrusion = new(path);
        await Assert.AllAsync([
            new BrepEdit.Extrude(path).Single(ModelGrid.Model, sheet),
            extrusion.Single(ModelGrid.Model, top),
            (extrusion with { Loop = Some(top.OuterLoop.LoopIndex) }).Single(ModelGrid.Model, top),
        ], async operation => {
            using Brep body = await RhinoHost.RunAsync(operation);
            Assert.Equal(BrepSolidOrientation.Outward, body.SolidOrientation);
            Assert.Equal(60d, body.GetVolume(), body.GetArea() * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(2, 1.5, 2d + rise / 2d), body.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
        });
        _ = await Expect.FailReasonAsync((extrusion with { Loop = Some(bottom.OuterLoop.LoopIndex) }).Run(ModelGrid.Model, top), RhinoReason.Mismatched);
    }
}
