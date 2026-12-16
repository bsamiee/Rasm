using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class ProximityTests {
    [Fact]
    public void TheClosestStationClampsToTheSegmentAndUsesItsOwnParameterDomain()
        => ModelGrid.Point.Select(ModelGrid.Size, ModelGrid.Fraction, ModelGrid.Size)
            .Sample(static (origin, width, fraction, height) => {
                using LineCurve line = new(new Line(origin, origin + width * Vector3d.XAxis), -5d, 3d);
                double station = 2d * fraction - 0.5d;
                double nearest = double.Clamp(station, 0d, 1d);
                Point3d query = origin + station * width * Vector3d.XAxis + height * Vector3d.ZAxis;
                ClosestPoint closest = Assert.Single(Closest.Foot(line, query, None).ThrowIfFail().ToSeq());
                RhinoHost.PointsClose(origin + nearest * width * Vector3d.XAxis, closest.Point, ModelGrid.Model.Absolute);
                Assert.Equal(8d * nearest - 5d, Assert.Single(closest.Parameters), ModelGrid.Model.Absolute);
                Assert.Equal(1, Vector3d.XAxis.IsParallelTo(Assert.Single(closest.Normal.ToSeq()), ModelGrid.Model.Angle));
            });

    [Fact]
    public void PointCloudSearchIncludesTheLimitItselfAndExcludesPointsJustBeyondIt()
        => ModelGrid.NearTolerance(ModelGrid.Model.Absolute).Select(ModelGrid.Point).Sample(static (distance, origin) => {
            using PointCloud cloud = new();
            cloud.Add(origin + new Vector3d(0, 0, 40), Vector3d.YAxis);
            cloud.Add(origin, Vector3d.XAxis);
            Point3d query = origin + distance * Vector3d.ZAxis;
            double limit = query.DistanceTo(origin);

            Assert.Empty(Closest.Foot(cloud, query, Some(limit / 2d)).ThrowIfFail().ToSeq());
            ClosestPoint found = Assert.Single(Closest.Foot(cloud, query, Some(limit)).ThrowIfFail().ToSeq());
            Assert.Equal(origin, found.Point);
            ComponentIndex component = Assert.Single(found.Component.ToSeq());
            Assert.Equal((ComponentIndexType.PointCloudPoint, 1), (component.ComponentIndexType, component.Index));
            Assert.Equal(Vector3d.XAxis, Assert.Single(found.Normal.ToSeq()));
        });

    [Fact]
    public async Task OnlyAnUnboundedSearchRequiresACandidate() {
        using LineCurve line = new(Point3d.Origin, new Point3d(10, 0, 0));

        _ = await Expect.FailReasonAsync(new Closest.ToAny([]).Run(line), RhinoReason.Missing);
        Assert.Empty((await RhinoHost.RunAsync(new Closest.ToAny([]) { Within = Some(2d) }.Run(line))).ToSeq());
    }

    [Fact]
    public async Task CurveSearchReturnsTheWinningCandidateAndBothClosestPoints() {
        using LineCurve source = new(new Point3d(0, 0, 0), new Point3d(10, 0, 0));
        using LineCurve farther = new(new Point3d(8, 5, 9), new Point3d(8, 5, 12));
        using LineCurve closer = new(new Point3d(3, 0, 2), new Point3d(3, 0, 4));
        Seq<GeometryBase> candidates = [farther, closer];

        ClosestPair found = Assert.Single((await RhinoHost.RunAsync(new Closest.ToAny(candidates).Run(source))).ToSeq());

        Assert.Same(closer, candidates[Assert.Single(found.Candidate.ToSeq())]);
        RhinoHost.PointsClose(new Point3d(3, 0, 0), found.OnSubject.Point, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(3, 0, 2), found.OnOther.Point, ModelGrid.Model.Absolute);
        Assert.Empty((await RhinoHost.RunAsync(new Closest.ToAny(candidates) { Within = Some(1d) }.Run(source))).ToSeq());
    }

    [Fact]
    public void OpenMeshAndOpenBrepCannotSupplyAVolumetricInterior() {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6), 1, 1);
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using Brep sheet = surface.ToBrep();

        _ = Expect.FailedReason(Interior.Closed.Validated(mesh), RhinoReason.Invalid);
        _ = Expect.FailedReason(Interior.Solid.Validated(sheet), RhinoReason.Invalid);
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(-1d)]
    [InlineData(double.NaN)]
    public async Task AnInvalidDistanceLimitCannotSilentlyBecomeAnUnboundedSearch(double limit) {
        using LineCurve line = new(Point3d.Origin, new Point3d(8, 0, 0));
        _ = await Expect.FailReasonAsync(new Closest.ToPoint(new Point3d(2, 0, 1)) { Within = Some(limit) }.Run(line), RhinoReason.OutOfRange);
    }

    [Fact]
    public Task TheNearestIndicesMinimizeDistanceIndependentlyForEveryQuery()
        => ModelGrid.Point.Array[6, 30].Select(ModelGrid.Point.Array[2, 6], Gen.Int[1, 5], Gen.Bool)
            .SampleAsync(static async (points, queries, count, scanned) => {
                using PointCloud cloud = new(points);
                SearchPoints source = scanned ? cloud : toSeq(points);
                Seq<Seq<int>> rows = await RhinoHost.RunAsync(Search.Neighbors(source, toSeq(queries), new Proximity.Nearest(count)));
                Assert.Equal(queries.Length, rows.Count);
                Assert.All(rows, (row, index) => {
                    Point3d query = queries[index];
                    Assert.Distinct(row);
                    Assert.Equal(points.Select(query.DistanceTo).Order().Take(count), row.Select(at => points[at].DistanceTo(query)).Order());
                });
            });

    [Fact]
    public async Task AnEmptyRadiusResultKeepsItsPlaceBetweenTwoSuccessfulQueries() {
        using PointCloud scan = new([new Point3d(7, 0, 0), new Point3d(1, 0, 0)]);
        Seq<Point3d> queries = [Point3d.Origin, new Point3d(4, 0, 0), new Point3d(8, 0, 0)];
        Seq<Seq<int>> rows = await RhinoHost.RunAsync(Search.Neighbors(scan, queries, new Proximity.Radius(2d)));
        Assert.Equal(Seq(Seq(1), Seq<int>(), Seq(0)), rows);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-1)]
    [InlineData(2)]
    public async Task TheRequestedNeighborCountMustFitTheAvailablePoints(int count)
        => await Expect.FailReasonAsync(Search.Neighbors(Seq(Point3d.Origin), [new Point3d(1, 2, 3)], new Proximity.Nearest(count)), RhinoReason.OutOfRange);

    [Theory]
    [InlineData(-1d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task AnEmptyIndexCannotHideAnInvalidRadius(double radius)
        => await Expect.FailReasonAsync(Search.Neighbors(Seq<Point3d>(), [Point3d.Origin], new Proximity.Radius(radius)), RhinoReason.OutOfRange);

    [Fact]
    public async Task AZeroRadiusOnAnEmptyIndexStillAnswersEveryQuery() {
        Seq<Seq<int>> rows = await RhinoHost.RunAsync(Search.Neighbors(Seq<Point3d>(), [Point3d.Origin, new Point3d(1, 2, 3)], new Proximity.Radius(0d)));
        Assert.Equal(Seq(Seq<int>(), Seq<int>()), rows);
    }

    [Fact]
    public async Task CancellationBetweenQueriesCannotReturnAPartialNeighborTable() {
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        using EnvIO environment = EnvIO.New(token: stop.Token);
        Seq<Point3d> queries = toSeq(Enumerable.Range(0, 3).Select(index => {
            Optional(index == 1 ? stop : null).Iter(static source => source.Cancel());
            return new Point3d(index, 0, 0);
        }));
        Fin<Seq<Seq<int>>> result = await Search.Neighbors(Seq(Point3d.Origin), queries, new Proximity.Nearest(1)).RunSafeAsync(environment);
        Assert.True(result.RequireFailure().IsCancellation);
    }
}
