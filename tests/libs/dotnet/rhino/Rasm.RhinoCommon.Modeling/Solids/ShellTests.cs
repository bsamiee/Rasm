using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ShellTests {
    [Fact]
    public async Task OffsettingAFaceToBothSidesGivesASeparateSheetOnEachSide() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 13), new Interval(0, 7));
        using Brep sheet = surface.ToBrep();
        using ShellShapes sides = await RhinoHost.RunAsync(new Shell.Thicken(0, 3d) { BothSides = true, Solid = false }.Run(ModelGrid.Model, sheet));
        Assert.Collection(sides.Values.OrderBy(static side => side.GetBoundingBox(accurate: true).Center.Z),
            static below => RhinoHost.PointsClose(new Point3d(6.5, 3.5, -3), below.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute),
            static above => RhinoHost.PointsClose(new Point3d(6.5, 3.5, 3), above.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute));
        Assert.All(sides.Values, static side => Assert.Equal(91d, side.GetArea(), 40d * ModelGrid.Model.Absolute));
    }

    [Theory]
    [InlineData(2d)]
    [InlineData(-2d)]
    public async Task ASolidOffsetToEitherSideFacesOut(double distance) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 13), new Interval(0, 7));
        using Brep sheet = surface.ToBrep();
        using ShellShapes offset = await RhinoHost.RunAsync(new Shell.Offset(distance) { Solid = true }.Run(ModelGrid.Model, sheet));
        Brep slab = Assert.Single(offset.Values);
        Assert.Equal(BrepSolidOrientation.Outward, slab.SolidOrientation);
        Assert.Equal(182d, slab.GetVolume(), slab.GetArea() * ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(6.5, 3.5, distance / 2d), slab.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
    }
}
