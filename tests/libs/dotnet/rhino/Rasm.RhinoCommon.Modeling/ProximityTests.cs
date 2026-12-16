using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class ProximityTests {
    [Fact]
    public void LineNearestReturnsTheOrthogonalProjectionAndItsParameterUnderTranslation()
        => ModelGrid.Point.Select(ModelGrid.Size, ModelGrid.Fraction.Where(static fraction => fraction is >= 0.1 and <= 0.9), ModelGrid.Size)
            .Sample(static (origin, width, fraction, height) => {
                using LineCurve line = new(origin, origin + width * Vector3d.XAxis);
                Point3d projected = origin + fraction * width * Vector3d.XAxis;

                ClosestPoint closest = Assert.Single(Closest.Foot(line, projected + height * Vector3d.ZAxis, None).ThrowIfFail().ToSeq());

                Assert.InRange(closest.Point.DistanceTo(projected), 0d, ModelGrid.Model.Absolute);
                Assert.True(closest.Component.IsNone);
                Assert.InRange(line.PointAt(Assert.Single(closest.Parameters)).DistanceTo(projected), 0d, ModelGrid.Model.Absolute);
                Assert.InRange((Assert.Single(closest.Normal.ToSeq()) - Vector3d.XAxis).Length, 0d, ModelGrid.Model.Absolute);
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
            Assert.Empty(found.Parameters);
            Assert.Equal(Vector3d.XAxis, Assert.Single(found.Normal.ToSeq()));
            Assert.Equal(origin, Assert.Single(Closest.Foot(cloud, query, Some(2d * limit)).ThrowIfFail().ToSeq()).Point);
        });

    [Fact]
    public async Task EmptyUnboundedSearchIsMissingButAnEmptyBoundedSearchIsNotAnError() {
        using LineCurve line = new(Point3d.Origin, new Point3d(10, 0, 0));

        Assert.Equal(RhinoReason.Missing, (await new Closest.ToAny([]).Run(line).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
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
        Assert.InRange(found.OnSubject.Point.DistanceTo(new Point3d(3, 0, 0)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(found.OnOther.Point.DistanceTo(new Point3d(3, 0, 2)), 0d, ModelGrid.Model.Absolute);
        Assert.Empty((await RhinoHost.RunAsync(new Closest.ToAny(candidates) { Within = Some(1d) }.Run(source))).ToSeq());
    }

    [Fact]
    public void OpenMeshAndOpenBrepCannotSupplyAVolumetricInterior() {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6), 1, 1);
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using Brep sheet = surface.ToBrep();

        Assert.Equal(RhinoReason.Invalid, Interior.Closed.Validated(mesh).RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Equal(RhinoReason.Invalid, Interior.Solid.Validated(sheet).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(-1d)]
    [InlineData(double.NaN)]
    public async Task AnInvalidDistanceLimitCannotSilentlyBecomeAnUnboundedSearch(double limit) {
        using LineCurve line = new(Point3d.Origin, new Point3d(8, 0, 0));
        await Expect.FailReasonAsync(new Closest.ToPoint(new Point3d(2, 0, 1)) { Within = Some(limit) }.Run(line), RhinoReason.OutOfRange);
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

    [Theory]
    [InlineData(0)]
    [InlineData(-1)]
    public async Task ARequestForFewerThanOneNeighborIsOutOfRange(int count)
        => await Expect.FailReasonAsync(Search.Neighbors(Seq(Point3d.Origin), [new Point3d(1, 2, 3)], new Proximity.Nearest(count)), RhinoReason.OutOfRange);
}
