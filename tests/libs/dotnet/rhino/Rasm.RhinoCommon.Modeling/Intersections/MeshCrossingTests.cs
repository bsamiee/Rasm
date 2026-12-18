using CsCheck;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino.Geometry.Intersect;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MeshCrossingTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task BetweenMeshPairsPreserveTheTwoSetsIndexSpaces(bool fast) {
        using Mesh first = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
        using Mesh crossing = Mesh.CreateFromBox(new BoundingBox(5, 4, 3, 15, 14, 13), 1, 1, 1);
        using Mesh apart = Mesh.CreateFromBox(new BoundingBox(30, 30, 30, 40, 40, 40), 1, 1, 1);
        using Mesh contained = Mesh.CreateFromBox(new BoundingBox(1, 1, 1, 2, 2, 2), 1, 1, 1);
        IntersectingMeshPair pair = Assert.Single(await RhinoHost.RunAsync(
            new MeshPairs { Fast = fast }.Run(ModelGrid.Model, new Sets<Mesh>.Between([apart, first], [crossing, contained]))));
        Assert.Equal((1, 0), (pair.MeshIndexA, pair.MeshIndexB));
    }

    [Fact]
    public Task OneFoldedMeshReportsTheEntireSegmentWhereItsTwoSheetsCross()
        => Gen.Int[1, 4].Select(Gen.Int[2, 6]).SampleAsync(static async (x, reach) => {
            using Mesh folded = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(-5, 5), new Interval(-reach, reach), 1, 1);
            using Mesh upright = Mesh.CreateFromPlane(new Plane(new Point3d(x, 0, 0), Vector3d.YAxis, Vector3d.ZAxis),
                new Interval(-9, 9), new Interval(-3, 3), 1, 1);
            folded.Append(upright);
            using MeshCrossingShapes crossing = await RhinoHost.RunAsync(new MeshCrossing().Run(ModelGrid.Model, folded));
            Assert.Empty(crossing.Overlaps);
            Assert.Equal(2d * reach, crossing.Values.Sum(static line => line.GetLength()), ModelGrid.Model.MeshIntersection);
            Point3d[] points = [.. crossing.Values.SelectMany(static curve => curve.ToPolyline())];
            Assert.All(points, point => {
                Assert.Equal(x, point.X, ModelGrid.Model.MeshIntersection);
                Assert.Equal(0d, point.Z, ModelGrid.Model.MeshIntersection);
            });
            Assert.Equal(-reach, points.Min(static point => point.Y), ModelGrid.Model.MeshIntersection);
            Assert.Equal(reach, points.Max(static point => point.Y), ModelGrid.Model.MeshIntersection);
        }, iter: 12);

    [Fact]
    public async Task ARepeatedMeshCannotClashWithItselfOrDuplicateAnotherContact() {
        using Mesh first = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
        using Mesh crossing = Mesh.CreateFromBox(new BoundingBox(5, 4, 3, 15, 14, 13), 1, 1, 1);
        Assert.NotNull(first);
        Assert.NotNull(crossing);
        MeshClashes contact = new(0.1d) { MaximumEvents = 8 };
        MeshClash hit = Assert.Single(await RhinoHost.RunAsync(contact.Run(new Sets<Mesh>.Within([first, crossing, first]))));
        Assert.NotSame(hit.MeshA, hit.MeshB);
        Assert.Contains(first, new[] { hit.MeshA, hit.MeshB });
        Assert.Contains(crossing, new[] { hit.MeshA, hit.MeshB });
    }
}
