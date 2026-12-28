using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FaceExtrusionTests {
    [Theory]
    [InlineData(-5)]
    [InlineData(5)]
    public async Task ExtrudingASheetByItsBrepFaceOrLoopEnclosesTheSameOutwardPrism(int rise) {
        using PlaneSurface sheet = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep source = sheet.ToBrep();
        Assert.NotNull(source);
        BrepFace face = Assert.Single(source.Faces);
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, rise));
        FaceExtrusion.Along extrusion = new(path);
        await Assert.AllAsync([
            new BrepEdit.Extrude(path).Single(ModelGrid.Model, source),
            extrusion.Single(ModelGrid.Model, face),
            (extrusion with { Loop = Some(face.OuterLoop.LoopIndex) }).Single(ModelGrid.Model, face),
        ], async operation => {
            using Brep solid = await RhinoHost.RunAsync(operation);
            Assert.Equal(BrepSolidOrientation.Outward, solid.SolidOrientation);
            Assert.Equal(12d * Math.Abs(rise), solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(2, 1.5, rise / 2d), solid.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task ExtrudingOneFaceOfABoxReturnsTheBodyAboveThatFaceAlone() {
        using Brep box = new BoundingBox(0, 0, 0, 4, 3, 2).ToBrep();
        Assert.NotNull(box);
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, 5));
        BrepFace top = box.Faces.Single(static face => face.GetBoundingBox(accurate: true).Min.Z is 2d);
        using Brep body = await RhinoHost.RunAsync(new FaceExtrusion.Along(path).Run(ModelGrid.Model, top));
        Assert.True(body.IsSolid);
        Assert.Equal(60d, body.GetVolume(), body.GetArea() * ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(2, 1.5, 4.5), body.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ALoopFromTheOppositeFaceCannotBeUsedForExtrusion() {
        using Brep box = new BoundingBox(0, 0, 0, 4, 3, 2).ToBrep();
        Assert.NotNull(box);
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, 5));
        BrepFace top = box.Faces.Single(static face => face.GetBoundingBox(accurate: true).Min.Z is 2d);
        BrepFace bottom = box.Faces.Single(static face => face.GetBoundingBox(accurate: true).Max.Z is 0d);
        FaceExtrusion.Along extrusion = new(path) { Loop = Some(bottom.OuterLoop.LoopIndex) };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(extrusion.Run(ModelGrid.Model, top), RhinoReason.Mismatched);
        Assert.Equal((bottom.OuterLoop.LoopIndex, top.FaceIndex), Assert.IsType<(int, int)>(fault.Subject));
    }
}
