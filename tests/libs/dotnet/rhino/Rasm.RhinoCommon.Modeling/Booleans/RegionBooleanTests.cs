using Rasm.RhinoCommon.Modeling.Booleans;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Booleans;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RegionBooleanTests {
    [Fact]
    public async Task ARegionSelectedInsideAnAnnulusNamesItsOuterBoundaryAndItsHole() {
        using ArcCurve hole = new(new Circle(2d));
        using ArcCurve outer = new(new Circle(5d));
        RegionBoolean.Bounded bounded = new(Plane.WorldXY) { Around = [new(3, 0, 0)] };
        using RegionShapes selected = await RhinoHost.RunAsync(bounded.Run(ModelGrid.Model, new Operands<Curve>([hole, outer])));
        (Seq<int> boundaries, Seq<int> points) = Assert.Single(selected.Regions);
        Assert.Equal(Seq(0), points);
        Assert.Equal([0, 1], boundaries.Order());
        Assert.Equal(2, selected.Values.Count);
        Assert.Equal(2, selected.Sources.Count);
        Assert.All(boundaries, index => {
            Curve boundary = selected.Values[index];
            int source = Assert.Single(selected.Sources[index]);
            Assert.Equal(source == 0 ? 2d : 5d, boundary.GetLength() / double.Tau, ModelGrid.Model.Absolute);
            Assert.NotEmpty(selected.Segments[index]);
            Assert.All(selected.Segments[index], segment => Assert.Equal(source, segment.Curve));
        });
        Assert.Equal([0, 1], selected.Sources.Flatten().Order());
    }
}
