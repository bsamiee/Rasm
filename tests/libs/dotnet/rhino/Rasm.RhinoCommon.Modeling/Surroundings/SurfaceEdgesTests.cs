using Rasm.RhinoCommon.Modeling.Surroundings;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surroundings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SurfaceEdgesTests {
    [Fact]
    public async Task AWallNamesTheEdgesOfItsWindowAndOfADoorThatReachesItsFoot() {
        using Brep whole = new BoundingBox(0, 0, 0, 10, 1, 4).ToBrep();
        using Brep window = new BoundingBox(3, -1, 1, 6, 2, 3).ToBrep();
        using Brep door = new BoundingBox(7, -1, -1, 9, 2, 3).ToBrep();
        using Brep wall = Assert.Single(Brep.CreateBooleanDifference([whole], [window, door], ModelGrid.Model.Absolute));
        using EdgeLines lines = await RhinoHost.RunAsync(new SurfaceEdges { Join = false }.Run(ModelGrid.Model, wall));
        Dictionary<(EdgeKind, EdgePlace), double> lengths = lines.Values.Zip(lines.Edges)
            .GroupBy(static row => Assert.Single(row.Second) is var edge ? (edge.Kind, edge.Place) : default, static row => row.First.GetLength())
            .ToDictionary(static group => group.Key, static group => group.Sum());
        (EdgePlace Place, double Length)[] expected = [
            (EdgePlace.Corner, 16d), (EdgePlace.Jamb, 20d), (EdgePlace.Sill, 6d), (EdgePlace.Head, 10d), (EdgePlace.Coping, 22d), (EdgePlace.Drip, 20d),
        ];
        Assert.All(expected, row => Assert.Equal(row.Length, lengths[(EdgeKind.Arris, row.Place)], ModelGrid.Model.Absolute));
        Assert.Equal(6d, lengths[(EdgeKind.InnerCorner, EdgePlace.Elsewhere)], ModelGrid.Model.Absolute);
        Assert.Equal(expected.Length + 1, lengths.Count);
    }
}
