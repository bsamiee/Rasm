using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrimitiveBrepTests {
    [Fact]
    public async Task ABaseballSeamTurnsWithThePlaneOfItsSphere() {
        Plane tilted = new(new Point3d(4d, -3d, 7d), new Vector3d(1d, 2d, 2d));
        PrimitiveBrep operation = new() { SphereSeams = SphereSeams.Baseball };
        using Brep level = await RhinoHost.RunAsync(operation.Run(ModelGrid.Model, new Sphere(Plane.WorldXY, 5d)));
        using Brep turned = await RhinoHost.RunAsync(operation.Run(ModelGrid.Model, new Sphere(tilted, 5d)));
        Assert.True(turned.IsSolid);
        Transform placed = Transform.PlaneToPlane(Plane.WorldXY, tilted);
        Assert.All(level.Vertices, vertex => Assert.Contains(turned.Vertices, other =>
            other.Location.DistanceTo(placed * vertex.Location) <= 0.01d));
    }
}

public sealed class BrepConversionTests {
    [Fact]
    public async Task ConvertingABrepDoesNotHandOwnershipOfTheOriginalToTheCaller() {
        using Brep original = new BoundingBox(0, 0, 0, 2, 3, 5).ToBrep();
        Assert.NotNull(original);
        using (Brep converted = await RhinoHost.RunAsync(new BrepConversion().Run(ModelGrid.Model, original))) {
            Assert.True(converted.Translate(Vector3d.XAxis));
            RhinoHost.PointsClose(new Point3d(2, 1.5, 2.5), converted.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
        }

        RhinoHost.PointsClose(new Point3d(1, 1.5, 2.5), original.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
    }
}

public sealed class BrepCombinationTests {
    [Fact]
    public async Task AnInvalidSheetIsRefusedByItsPositionWhileItsNeighborsJoin() {
        using PlaneSurface left = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using PlaneSurface right = new(Plane.WorldXY, new Interval(4, 9), new Interval(0, 3));
        using Brep first = left.ToBrep();
        Assert.NotNull(first);
        using Brep broken = left.ToBrep();
        Assert.NotNull(broken);
        using Brep last = right.ToBrep();
        Assert.NotNull(last);
        _ = broken.Faces.Add(0);
        Assert.False(broken.IsValid);
        using Shapes<Brep> joined = await RhinoHost.RunAsync(BrepCombination.Joined.Attempt(ModelGrid.Model, [first, broken, last]));
        Assert.Equal(27d, Assert.Single(joined.Values).GetArea(), 24d * ModelGrid.Model.Absolute);
        Assert.Equal(Seq(0, 2), toSeq(Assert.Single(joined.Sources).Order()));
        Assert.Equal(Seq(1), Assert.Single(joined.Refused).At);
        Assert.Equal(Some(1), (await Expect.FailReasonAsync(BrepCombination.Joined.Run(ModelGrid.Model, [first, broken, last]), RhinoReason.Invalid)).Index);
    }
}
