using Rasm.RhinoCommon.Modeling.Analysis;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SurfaceEdgesTests {
    [Fact]
    public async Task AWallNamesTheEdgesOfItsWindowAndOfADoorThatReachesItsFootAsASolidAndAsAMesh() {
        using Brep whole = new BoundingBox(0, 0, 0, 10, 1, 4).ToBrep();
        using Brep window = new BoundingBox(3, -1, 1, 6, 2, 3).ToBrep();
        using Brep door = new BoundingBox(7, -1, -1, 9, 2, 3).ToBrep();
        using Brep wall = Assert.Single(Brep.CreateBooleanDifference([whole], [window, door], ModelGrid.Model.Absolute));
        using Mesh imported = new();
        imported.Append(Mesh.CreateFromBrep(wall, MeshingParameters.FastRenderMesh));
        imported.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true);
        (EdgePlace Place, double Length)[] expected = [
            (EdgePlace.Corner, 16d), (EdgePlace.Jamb, 20d), (EdgePlace.Sill, 6d), (EdgePlace.Head, 10d), (EdgePlace.Coping, 22d), (EdgePlace.Drip, 20d),
        ];
        foreach (GeometryBase subject in new GeometryBase[] { wall, imported }) {
            using EdgeLines lines = await RhinoHost.RunAsync(new SurfaceEdges().Run(ModelGrid.Model, subject));
            Dictionary<(EdgeKind, EdgePlace), double> lengths = lines.Rows.GroupBy(static row => (row.Kind, row.Place), static row => row.Curve.GetLength())
                .ToDictionary(static group => group.Key, static group => group.Sum());
            Assert.All(expected, row => Assert.Equal(row.Length, lengths[(EdgeKind.Arris, row.Place)], ModelGrid.Model.Absolute));
            Assert.Equal(6d, lengths[(EdgeKind.InnerCorner, EdgePlace.Elsewhere)], ModelGrid.Model.Absolute);
            Assert.Equal(expected.Length + 1, lengths.Count);
        }
    }

    [Fact]
    public async Task ARoundWindowHasASillBelowAndAHeadAboveItsJambs() {
        using Brep whole = new BoundingBox(0, 0, 0, 10, 1, 10).ToBrep();
        using Brep round = new Cylinder(new Circle(new Plane(new Point3d(5, -1, 5), Vector3d.YAxis), 2d), 3d).ToBrep(capBottom: true, capTop: true);
        using Brep wall = Assert.Single(Brep.CreateBooleanDifference([whole], [round], ModelGrid.Model.Absolute));
        using EdgeLines lines = await RhinoHost.RunAsync(new SurfaceEdges().Run(ModelGrid.Model, wall));
        BoundingBox Of(EdgePlace place) => lines.Rows.Filter(row => row.Place == place).Fold(BoundingBox.Empty, static (box, row) => BoundingBox.Union(box, row.Curve.GetBoundingBox(accurate: true)));
        double rise = 2d * Math.Sqrt(0.5);
        Assert.Equal((3d, 5d - rise), (Of(EdgePlace.Sill).Min.Z, Of(EdgePlace.Sill).Max.Z), (expected, actual) => Close(expected.Item1, actual.Item1) && Close(expected.Item2, actual.Item2));
        Assert.Equal((5d + rise, 7d), (Of(EdgePlace.Head).Min.Z, Of(EdgePlace.Head).Max.Z), (expected, actual) => Close(expected.Item1, actual.Item1) && Close(expected.Item2, actual.Item2));

        static bool Close(double expected, double actual) => Math.Abs(expected - actual) < 0.05;
    }
}
