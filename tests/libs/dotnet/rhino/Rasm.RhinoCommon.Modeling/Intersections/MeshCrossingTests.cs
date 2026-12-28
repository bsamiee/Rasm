using CsCheck;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino.Geometry.Intersect;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshCrossingTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task BetweenMeshPairsPreserveTheTwoSetsIndexSpaces(bool overlaps) {
        using Mesh first = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
        using Mesh crossing = Assert.IsType<Mesh>(Mesh.CreateFromBox(new BoundingBox(5, 4, 3, 15, 14, 13), 1, 1, 1));
        using Mesh apart = Mesh.CreateFromBox(new BoundingBox(30, 30, 30, 40, 40, 40), 1, 1, 1);
        using Mesh contained = Assert.IsType<Mesh>(Mesh.CreateFromBox(new BoundingBox(1, 1, 1, 2, 2, 2), 1, 1, 1));
        IntersectingMeshPair pair = Assert.Single(await RhinoHost.RunAsync(
            new MeshCrossing { Overlaps = overlaps }.Pairs(ModelGrid.Model, new Operands<Mesh>([apart, first], Seq(crossing, contained)))));
        Assert.Equal((1, 0), (pair.MeshIndexA, pair.MeshIndexB));
    }

    [Fact]
    public Task OneFoldedMeshReportsTheEntireSegmentWhereItsTwoSheetsCross()
        => Gen.Int[1, 4].Select(Gen.Int[2, 6]).SampleAsync(static async (x, reach) => {
            using Mesh folded = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(-5, 5), new Interval(-reach, reach), 1, 1);
            using Mesh upright = Mesh.CreateFromPlane(new Plane(new Point3d(x, 0, 0), Vector3d.YAxis, Vector3d.ZAxis), new Interval(-9, 9), new Interval(-3, 3), 1, 1);
            folded.Append(upright);
            using MeshCrossingShapes crossing = await RhinoHost.RunAsync(new MeshCrossing().Run(ModelGrid.Model, new Operands<Mesh>([folded])));
            BoundingBox span = crossing.Values.Fold(BoundingBox.Empty, static (box, line) => BoundingBox.Union(box, line.GetBoundingBox(accurate: true)));
            Assert.Empty(crossing.Overlaps);
            Assert.Equal(2d * reach, crossing.Values.Sum(static line => line.GetLength()), ModelGrid.Model.MeshIntersection);
            RhinoHost.PointsClose(new Point3d(x, -reach, 0), span.Min, ModelGrid.Model.MeshIntersection);
            RhinoHost.PointsClose(new Point3d(x, reach, 0), span.Max, ModelGrid.Model.MeshIntersection);
        }, iter: 12);

    [Fact]
    public async Task ARepeatedMeshCannotClashWithItselfOrDuplicateAnotherContact() {
        using Mesh first = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
        using Mesh crossing = Mesh.CreateFromBox(new BoundingBox(5, 4, 3, 15, 14, 13), 1, 1, 1);
        MeshClashes contact = new(0.1d) { MaximumEvents = 8 };
        (int a, int b, Point3d _) = Assert.Single(await RhinoHost.RunAsync(contact.Run(new Operands<Mesh>([first, crossing, first]))));
        Assert.Equal([0, 1], new[] { a, b }.Order());
    }
}
