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
        using Brep original = new Box(new BoundingBox(0, 0, 0, 2, 3, 5)).ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(original);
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
            Assert.NotNull(solid);
            double fromX = plane.Origin.X + double.Min(0d, height);
            double toX = plane.Origin.X + double.Max(0d, height);
            BoundingBox bounds = solid.GetBoundingBox(accurate: true);
            Assert.True(solid.IsSolid);
            Assert.Equal(10d * rise, solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
            Assert.Equal(fromX, bounds.Min.X, ModelGrid.Model.Absolute);
            Assert.Equal(toX, bounds.Max.X, ModelGrid.Model.Absolute);
            Assert.False(solid.IsPointInside(plane.PointAt(2.5d, 1.5d, height / 2d), ModelGrid.Model.Absolute, strictlyIn: true));
            Assert.True(solid.IsPointInside(plane.PointAt(0.5d, 1.5d, height / 2d), ModelGrid.Model.Absolute, strictlyIn: true));
        }, iter: 24);

    [Fact]
    public async Task ALoopFromTheOppositeFaceCannotBeUsedForExtrusion() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 4, 3, 2)).ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(box);
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, 5));
        BrepFace top = box.Faces.Single(static face => face.GetBoundingBox(accurate: true).Min.Z is 2d);
        BrepFace bottom = box.Faces.Single(static face => face.GetBoundingBox(accurate: true).Max.Z is 0d);
        FaceExtrusion.Along extrusion = new(path) { Loop = Some(bottom.OuterLoop.LoopIndex) };
        _ = await Expect.FailReasonAsync(extrusion.Run(ModelGrid.Model, top), RhinoReason.Mismatched);
    }
}
