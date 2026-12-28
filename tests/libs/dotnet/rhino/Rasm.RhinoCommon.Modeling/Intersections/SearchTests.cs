using System.Collections.Concurrent;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SearchTests {
    [Theory]
    [InlineData(0.5, true)]
    [InlineData(2, false)]
    public async Task BetweenSearchUsesTheRequestedDistanceAndPreservesTheOperandIndices(double gapFactor, bool within) {
        double tolerance = ModelGrid.Model.Absolute;
        Seq<BoundingBox> first = [new BoundingBox(60, 60, 60, 65, 65, 65), new BoundingBox(0, 0, 0, 10, 10, 10)];
        Seq<BoundingBox> second = [new BoundingBox(2, 2, 2, 4, 4, 4), new BoundingBox(10 + gapFactor * tolerance, 2, 2, 15, 5, 5)];
        Seq<(int First, int Second)> overlaps = await RhinoHost.RunAsync(Search.Overlaps(first, tolerance, second));
        (int, int)[] expected = within ? [(1, 0), (1, 1)] : [(1, 0)];
        Assert.Equal(expected, overlaps.Order());
    }

    [Fact]
    public async Task WithinSearchReportsEachDistinctOverlappingPairOnce() {
        Seq<BoundingBox> boxes = [
            new BoundingBox(10, 10, 10, 14, 14, 14),
            new BoundingBox(0, 0, 0, 5, 5, 5),
            new BoundingBox(12, 11, 13, 15, 17, 15),
            new BoundingBox(4, 1, 1, 6, 4, 4),
        ];
        Seq<(int First, int Second)> overlaps = await RhinoHost.RunAsync(Search.Overlaps(boxes, ModelGrid.Model.Absolute));
        Assert.Equal(Seq((0, 2), (1, 3)), overlaps.Select(static pair => (Math.Min(pair.First, pair.Second), Math.Max(pair.First, pair.Second))).Order());
    }

    [Fact]
    public async Task BoxAndSphereQueriesKeepTheirOwnRowsIncludingAnEmptyRegion() {
        Seq<BoundingBox> boxes = [new BoundingBox(0, 0, 0, 2, 2, 2), new BoundingBox(4, 4, 0, 6, 6, 2), new BoundingBox(4, 0, 0, 6, 2, 2)];
        Assert.Collection(await RhinoHost.RunAsync(Search.Within(boxes, [
            new BoundingBox(-2, -2, -2, 5, 5, 2), new Sphere(Point3d.Origin, 5d), new BoundingBox(-10, -10, -10, -8, -8, -8),
        ])),
            static row => Assert.Equal([0, 1, 2], row.Order()),
            static row => Assert.Equal([0, 2], row.Order()),
            static row => Assert.Empty(row));
    }

    [Fact]
    public Task TheNearestIndicesMinimizeDistanceIndependentlyForEveryQuery()
        => ModelGrid.Point.Array[6, 30].Select(ModelGrid.Point.Array[2, 6], Gen.Int[1, 5], Gen.Bool)
            .SampleAsync(static async (points, queries, count, scanned) => {
                using PointCloud cloud = new();
                cloud.AddRange(points);
                SearchPoints source = scanned ? cloud : toSeq(points);
                Seq<Seq<int>> rows = await RhinoHost.RunAsync(Search.Neighbors(source, toSeq(queries), new Proximity.Nearest(count)));
                Assert.Equal(queries.Length, rows.Count);
                Assert.All(rows, (row, index) => {
                    Point3d query = queries[index];
                    Assert.Distinct(row);
                    Assert.Equal(points.Select(query.DistanceTo).Order().Take(count), row.Select(at => points[at].DistanceTo(query)).Order());
                });
            });

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task RadiusQueriesKeepEveryMissAndRefuseAnInvalidRadiusEvenWhenTheWholeIndexIsEmpty(bool empty) {
        using PointCloud scan = empty ? new() : new([new Point3d(7, 0, 0), new Point3d(1, 0, 0)]);
        Seq<Point3d> queries = [Point3d.Origin, new Point3d(4, 0, 0), new Point3d(8, 0, 0)];
        Seq<Seq<int>> expected = empty ? [[], [], []] : [[1], [], [0]];
        Assert.Equal(expected, await RhinoHost.RunAsync(Search.Neighbors(scan, queries, new Proximity.Radius(2d))));
        _ = await Expect.FailReasonAsync(Search.Neighbors(scan, queries, new Proximity.Radius(double.NaN)), RhinoReason.OutOfRange);
    }

    [Fact]
    public async Task CancellationStopsReadingQueries() {
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        ConcurrentQueue<int> read = new();
        Seq<Point3d> queries = Seq(0, 1, 2).Map(index => {
            read.Enqueue(index);
            Conversions.Present(index is 1, stop).Iter(static source => source.Cancel());
            return new Point3d(index, 0, 0);
        });
        WrappedErrorExpectedException failure = await Assert.ThrowsAsync<WrappedErrorExpectedException>(() =>
            Search.Neighbors(Seq(Point3d.Origin), queries, new Proximity.Nearest(1)).RunAsync(stop.Token).AsTask());
        Assert.Equal(Errors.Cancelled, failure.ToError());
        Assert.Equal([0, 1], read);
    }
}
