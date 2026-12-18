using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BrepFormTests {

    // --- [CONVERSION]

    [Fact]
    public async Task ConvertingABrepDoesNotHandOwnershipOfTheOriginalToTheCaller() {
        using Brep original = new BoundingBox(0, 0, 0, 2, 3, 5).ToBrep() ?? throw NotNullException.ForNullValue();
        using (Brep converted = await RhinoHost.RunAsync(new BrepConversion().Run(ModelGrid.Model, original).Bind(static made => made.Only))) {
            Assert.True(converted.Translate(Vector3d.XAxis));
            RhinoHost.PointsClose(new Point3d(2, 1.5, 2.5), converted.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
        }

        RhinoHost.PointsClose(new Point3d(1, 1.5, 2.5), original.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
    }

    // --- [EXTRUSION]

    [Fact]
    public Task AProfileHoleStaysOpenThroughEitherSignedExtrusion()
        => Gen.Int[1, 10].Select(Gen.Bool).SampleAsync(static async (rise, negative) => {
            Plane plane = new(new Point3d(6, -4, 7), Vector3d.YAxis, Vector3d.ZAxis);
            using PolylineCurve outer = new(new Rectangle3d(plane, new Interval(0, 4), new Interval(0, 3)).ToPolyline());
            using PolylineCurve inner = new(new Rectangle3d(plane, new Interval(2, 3), new Interval(0.5, 2.5)).ToPolyline());
            double height = negative ? -rise : rise;
            using Extrusion extruded = await RhinoHost.RunAsync(new ProfileExtrusion(plane, height) { Nested = true }
                .Run(ModelGrid.Model, [outer, inner]).Bind(static made => made.Only));
            using Brep solid = extruded.ToBrep() ?? throw NotNullException.ForNullValue();
            BoundingBox bounds = solid.GetBoundingBox(accurate: true);
            Assert.True(solid.IsSolid);
            Assert.Equal(10d * rise, solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
            Assert.Equal(plane.Origin.X + height / 2d, bounds.Center.X, ModelGrid.Model.Absolute);
            Assert.Equal(rise, bounds.Diagonal.X, ModelGrid.Model.Absolute);
            Assert.False(solid.IsPointInside(plane.PointAt(2.5d, 1.5d, height / 2d), ModelGrid.Model.Absolute, strictlyIn: true));
            Assert.True(solid.IsPointInside(plane.PointAt(0.5d, 1.5d, height / 2d), ModelGrid.Model.Absolute, strictlyIn: true));
        }, iter: 24);

    [Theory]
    [InlineData(-5)]
    [InlineData(5)]
    public async Task ExtrudingASheetByItsBrepFaceOrLoopEnclosesTheSameOutwardPrism(int rise) {
        using PlaneSurface sheet = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep source = sheet.ToBrep() ?? throw NotNullException.ForNullValue();
        BrepFace face = Assert.Single(source.Faces);
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, rise));
        FaceExtrusion.Along extrusion = new(path);
        await Assert.AllAsync([
            new BrepEdit.Extrude(path).Run(ModelGrid.Model, source),
            extrusion.Run(ModelGrid.Model, face),
            (extrusion with { Loop = Some(face.OuterLoop.LoopIndex) }).Run(ModelGrid.Model, face),
        ], async operation => {
            using Brep solid = await RhinoHost.RunAsync(operation.Bind(static made => made.Only));
            Assert.Equal(BrepSolidOrientation.Outward, solid.SolidOrientation);
            Assert.Equal(12d * Math.Abs(rise), solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(2, 1.5, rise / 2d), solid.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task ALoopFromTheOppositeFaceCannotBeUsedForExtrusion() {
        using Brep box = new BoundingBox(0, 0, 0, 4, 3, 2).ToBrep() ?? throw NotNullException.ForNullValue();
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, 5));
        BrepFace top = box.Faces.Single(static face => face.GetBoundingBox(accurate: true).Min.Z is 2d);
        BrepFace bottom = box.Faces.Single(static face => face.GetBoundingBox(accurate: true).Max.Z is 0d);
        FaceExtrusion.Along extrusion = new(path) { Loop = Some(bottom.OuterLoop.LoopIndex) };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(extrusion.Run(ModelGrid.Model, top), RhinoReason.Mismatched);
        Assert.Equal((bottom.OuterLoop.LoopIndex, top.FaceIndex), Assert.IsType<(int, int)>(fault.Subject));
    }
}
