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
        ((EdgeKind, EdgePlace) At, double Length)[] expected = [
            ((EdgeKind.InnerCorner, EdgePlace.Elsewhere), 6d), ((EdgeKind.Arris, EdgePlace.Corner), 16d), ((EdgeKind.Arris, EdgePlace.Jamb), 20d),
            ((EdgeKind.Arris, EdgePlace.Sill), 6d), ((EdgeKind.Arris, EdgePlace.Head), 10d), ((EdgeKind.Arris, EdgePlace.Coping), 22d), ((EdgeKind.Arris, EdgePlace.Drip), 20d),
        ];
        await Assert.AllAsync<GeometryBase>([wall, imported], async subject => {
            using EdgeLines lines = await RhinoHost.RunAsync(new SurfaceEdges().Run(ModelGrid.Model, subject));
            ILookup<(EdgeKind, EdgePlace), double> lengths = lines.Rows.ToLookup(static row => (row.Kind, row.Place), static row => row.Curve.GetLength());
            Assert.Equal(expected.Length, lengths.Count);
            Assert.All(expected, row => Assert.Equal(row.Length, lengths[row.At].Sum(), ModelGrid.Model.Absolute));
        });
    }

    [Fact]
    public async Task ARoundWindowHasASillBelowAndAHeadAboveItsJambs() {
        using Brep whole = new BoundingBox(0, 0, 0, 10, 1, 10).ToBrep();
        using Brep round = new Cylinder(new Circle(new Plane(new Point3d(5, -1, 5), Vector3d.YAxis), 2d), 3d).ToBrep(capBottom: true, capTop: true);
        using Brep wall = Assert.Single(Brep.CreateBooleanDifference([whole], [round], ModelGrid.Model.Absolute));
        using EdgeLines lines = await RhinoHost.RunAsync(new SurfaceEdges().Run(ModelGrid.Model, wall));
        double rise = 2d * Math.Sqrt(0.5);
        Assert.All(Seq((Place: EdgePlace.Sill, Bottom: 3d, Top: 5d - rise), (Place: EdgePlace.Head, Bottom: 5d + rise, Top: 7d)), row => {
            BoundingBox box = lines.Rows.Filter(line => line.Place == row.Place)
                .Fold(BoundingBox.Empty, static (held, line) => BoundingBox.Union(held, line.Curve.GetBoundingBox(accurate: true)));
            Assert.Equal(row.Bottom, box.Min.Z, 0.05);
            Assert.Equal(row.Top, box.Max.Z, 0.05);
        });
    }
}
