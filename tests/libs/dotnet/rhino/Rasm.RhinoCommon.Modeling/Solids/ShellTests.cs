using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ShellTests {
    [Fact]
    public async Task HollowingReportsWhichRequestedOpeningIsOutsideTheFaceTable() {
        using Brep box = new BoundingBox(0, 0, 0, 30, 20, 10).ToBrep();
        Assert.NotNull(box);
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(new Shell.Hollow([0, box.Faces.Count], 1d).Run(ModelGrid.Model, box), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), failure.Index);
    }

    [Fact]
    public async Task OffsettingAFaceToBothSidesGivesASeparateSheetOnEachSide() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 13), new Interval(0, 7));
        using Brep sheet = surface.ToBrep();
        Assert.NotNull(sheet);
        using EditShapes sides = await RhinoHost.RunAsync(new GeometryEdit.Offset(3d) { Face = new ComponentIndex(ComponentIndexType.BrepFace, 0), BothSides = true }.Tracked(ModelGrid.Model, sheet));
        Assert.Collection(sides.Values.OrderBy(static side => side.GetBoundingBox(accurate: true).Center.Z),
            static below => RhinoHost.PointsClose(new Point3d(6.5, 3.5, -3), below.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute),
            static above => RhinoHost.PointsClose(new Point3d(6.5, 3.5, 3), above.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute));
        Assert.All(sides.Values, static side => Assert.Equal(91d, Assert.IsType<Brep>(side).GetArea(), 40d * ModelGrid.Model.Absolute));
    }

    [Fact]
    public Task SignedSolidOffsetOfAPlaneEnclosesTheSlabBetweenTheTwoPlanes()
        => Gen.Int[1, 5].Select(Gen.Bool).SampleAsync(static async (thickness, upwards) => {
            double distance = upwards ? thickness : -thickness;
            using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 13), new Interval(0, 7));
            using Brep sheet = surface.ToBrep();
            Assert.NotNull(sheet);
            using Brep slab = await RhinoHost.RunAsync(new GeometryEdit.Offset(distance) { Solid = true }.Run<Brep>(ModelGrid.Model, sheet));
            Assert.Equal(BrepSolidOrientation.Outward, slab.SolidOrientation);
            Assert.Equal(13d * 7d * thickness, slab.GetVolume(), slab.GetArea() * ModelGrid.Model.Absolute);
            BoundingBox bounds = slab.GetBoundingBox(accurate: true);
            Assert.Equal(Math.Min(0d, distance), bounds.Min.Z, ModelGrid.Model.Absolute);
            Assert.Equal(Math.Max(0d, distance), bounds.Max.Z, ModelGrid.Model.Absolute);
        }, iter: 12);
}
