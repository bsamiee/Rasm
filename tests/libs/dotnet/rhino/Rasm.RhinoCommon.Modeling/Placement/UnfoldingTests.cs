using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnfoldingTests {
    [Fact]
    public async Task ACourseRunsRoundAWallWithAWindowAtItsOwnHeightAndIntoTheReveals() {
        const double Unit = 1000d;
        using Brep whole = new BoundingBox(0, 0, 0, 10 * Unit, 1 * Unit, 4 * Unit).ToBrep();
        using Brep window = new BoundingBox(3 * Unit, -1 * Unit, 1 * Unit, 6 * Unit, 2 * Unit, 3 * Unit).ToBrep();
        using Brep cut = Assert.Single(Assert.IsType<Brep[]>(Brep.CreateBooleanDifference([whole], [window], ModelGrid.Model.Absolute)));
        using Mesh wall = new();
        wall.Append(Mesh.CreateFromBrep(cut, MeshingParameters.FastRenderMesh));
        using UnfoldedMesh sheet = await RhinoHost.RunAsync(new Unfolding { Unit = Unit, Origin = Some(Point3d.Origin) }.Run(ModelGrid.Model, wall));

        int[] upright = [.. Enumerable.Range(0, wall.Faces.Count).Where(face => Math.Abs(sheet.Frames[face].ZAxis.Z) < 0.5)];
        Assert.All(upright, face => Assert.Equal(1d, sheet.Frames[face].YAxis.Z, 1e-9));
        Point3d[] corners = [.. sheet.Seams.Map(edge => wall.TopologyEdges.EdgeLine(edge)).Filter(static edge => Math.Abs(edge.UnitTangent.Z) > 0.5).Map(static edge => edge.From)
            .Filter(static at => at.X is < 1 or > 9999)];
        Assert.NotEmpty(corners);
        Assert.All(corners, static at => Assert.Equal((10_000d, 1_000d), (Math.Round(at.X, 2), Math.Round(at.Y, 2))));

        BoundingBox extent = sheet.Flat.GetBoundingBox(accurate: true);
        using LineCurve drawn = new(new Point3d(extent.Min.X - 1, 1.2, 0), new Point3d(extent.Max.X + 1, 1.2, 0));
        using Shapes<Curve> laid = await RhinoHost.RunAsync(sheet.Curves(ModelGrid.Model, [drawn]));
        ILookup<double, double> lengths = laid.Values.ToLookup(static curve => Math.Round(curve.GetBoundingBox(accurate: true).Max.Z, 2), static curve => curve.GetLength());
        Assert.Equal(18 * Unit, lengths[1.2 * Unit].Sum(), 0.1);
        Assert.Equal(3 * Unit, lengths[1 * Unit].Sum(), 0.1);
        Assert.Equal(2, lengths.Count);
    }

    [Fact]
    public async Task WallsOfDifferentHeightCarryOneSheetAcrossTheCornerTheyShare() {
        using Mesh tall = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 1, 4), 1, 1, 1);
        using Mesh low = Mesh.CreateFromBox(new BoundingBox(9, 1, 0, 10, 6, 3), 1, 1, 1);
        using Mesh walls = new();
        walls.Append([tall, low]);
        using UnfoldedMesh sheet = await RhinoHost.RunAsync(new Unfolding { Origin = Some(new Point3d(3, 0, 0)) }.Run(ModelGrid.Model, walls));
        Point2d At(Point3d point) => sheet.At(Assert.IsType<MeshPoint>(walls.ClosestMeshPoint(point, 0d)).FaceIndex, point);
        Assert.Equal(0d, At(new Point3d(3, 0, 0)).DistanceTo(Point2d.Origin), 1e-6);
        Assert.Equal((7.5, 2d), (Math.Round(At(new Point3d(10, 0.5, 2)).X, 6), Math.Round(At(new Point3d(10, 0.5, 2)).Y, 6)));
        Assert.Equal((11d, 2d), (Math.Round(At(new Point3d(10, 4, 2)).X, 6), Math.Round(At(new Point3d(10, 4, 2)).Y, 6)));
    }
}
