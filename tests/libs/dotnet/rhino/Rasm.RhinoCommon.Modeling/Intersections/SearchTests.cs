using System.Collections.Concurrent;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SearchTests {
    [Theory]
    [InlineData(0.5, true)]
    [InlineData(2, false)]
    public async Task BetweenSearchUsesTheRequestedDistanceAndPreservesTheOperandIndices(double gapFactor, bool within) {
        double tolerance = ModelGrid.Model.Absolute;
        double gap = tolerance * gapFactor;
        Seq<BoundingBox> first = [new BoundingBox(60, 60, 60, 65, 65, 65), new BoundingBox(0, 0, 0, 10, 10, 10)];
        Seq<BoundingBox> second = [new BoundingBox(2, 2, 2, 4, 4, 4), new BoundingBox(10 + gap, 2, 2, 15, 5, 5)];
        Seq<(int First, int Second)> overlaps = await RhinoHost.RunAsync(Search.Overlaps(new Sets<BoundingBox>.Between(first, second), tolerance));
        (int, int)[] expected = within ? [(1, 0), (1, 1)] : [(1, 0)];
        Assert.Equal(expected, overlaps.OrderBy(static pair => pair.First).ThenBy(static pair => pair.Second));
    }

    [Fact]
    public async Task WithinSearchReportsEachDistinctOverlappingPairOnce() {
        Seq<BoundingBox> boxes = [
            new BoundingBox(10, 10, 10, 14, 14, 14),
            new BoundingBox(0, 0, 0, 5, 5, 5),
            new BoundingBox(12, 11, 13, 15, 17, 15),
            new BoundingBox(4, 1, 1, 6, 4, 4),
        ];
        Seq<(int First, int Second)> overlaps = await RhinoHost.RunAsync(Search.Overlaps(new Sets<BoundingBox>.Within(boxes), ModelGrid.Model.Absolute));
        Assert.Equal(Seq((0, 2), (1, 3)), overlaps.Select(static pair => (Math.Min(pair.First, pair.Second), Math.Max(pair.First, pair.Second))).Order());
    }

    [Fact]
    public Task BoxAndSphereQueriesKeepTheirOwnRowsIncludingAnEmptyRegion()
        => ModelGrid.Size.SampleAsync(static async size => {
            Seq<BoundingBox> boxes = [
                new BoundingBox(0, 0, 0, size, size, size),
                new BoundingBox(2 * size, 2 * size, 0, 3 * size, 3 * size, size),
                new BoundingBox(2 * size, 0, 0, 3 * size, size, size),
            ];
            Seq<Seq<int>> hits = await RhinoHost.RunAsync(Search.Within(boxes, [
                new BoundingBox(-size, -size, -size, 2.5 * size, 2.5 * size, size),
                new Sphere(Point3d.Origin, 2.5 * size),
                new BoundingBox(-5 * size, -5 * size, -5 * size, -4 * size, -4 * size, -4 * size),
            ]));
            Assert.Collection(hits,
                static row => Assert.Equal(Seq(0, 1, 2), row.Order()),
                static row => Assert.Equal(Seq(0, 2), row.Order()),
                static row => Assert.Empty(row));
        });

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
    public async Task RadiusQueriesKeepEveryMissEvenWhenTheWholeIndexIsEmpty(bool empty) {
        using PointCloud scan = empty ? new() : new([new Point3d(7, 0, 0), new Point3d(1, 0, 0)]);
        Seq<Point3d> queries = [Point3d.Origin, new Point3d(4, 0, 0), new Point3d(8, 0, 0)];
        Seq<Seq<int>> rows = await RhinoHost.RunAsync(Search.Neighbors(scan, queries, new Proximity.Radius(2d)));
        Seq<Seq<int>> expected = empty ? [[], [], []] : [[1], [], [0]];
        Assert.Equal(expected, rows);
    }

    [Theory]
    [InlineData(-1d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task AnEmptyIndexCannotHideAnInvalidRadius(double radius)
        => await Expect.FailReasonAsync(Search.Neighbors(Seq<Point3d>(), [Point3d.Origin], new Proximity.Radius(radius)), RhinoReason.OutOfRange);

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task CancellationStopsReadingQueriesEvenWhenTheIndexIsEmpty(bool empty) {
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        Seq<Point3d> points = empty ? [] : [Point3d.Origin];
        Proximity proximity = empty ? new Proximity.Radius(1d) : new Proximity.Nearest(1);
        ConcurrentQueue<int> read = new();
        Seq<Point3d> queries = Seq(0, 1, 2).Map(index => {
            read.Enqueue(index);
            Conversions.Present(index is 1, stop).Iter(static source => source.Cancel());
            return new Point3d(index, 0, 0);
        });
        WrappedErrorExpectedException failure = await Assert.ThrowsAsync<WrappedErrorExpectedException>(() =>
            Search.Neighbors(points, queries, proximity).RunAsync(stop.Token).AsTask());
        Assert.Equal(Errors.Cancelled, failure.ToError());
        Assert.Equal([0, 1], read);
    }
}
