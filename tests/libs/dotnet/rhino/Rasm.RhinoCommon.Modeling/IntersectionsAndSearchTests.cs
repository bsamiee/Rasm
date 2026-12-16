using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino.Geometry.Intersect;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class IntersectionsAndSearchTests {

    // --- [CURVE_CROSSINGS]

    [Fact]
    public async Task ValidatedCrossingRetainsBothCurveParametersAndTheValidationResult() {
        using LineCurve horizontal = new(new Point3d(-3, 2, 0), new Point3d(9, 2, 0)) { Domain = new Interval(-4, 8) };
        using LineCurve vertical = new(new Point3d(1, -4, 0), new Point3d(1, 4, 0)) { Domain = new Interval(10, 18) };
        CurveEvents crossed = await RhinoHost.RunAsync(new CurveCrossing.WithCurve(vertical).Run(ModelGrid.Model, horizontal));
        CurveEvent.Touch crossing = Assert.IsType<CurveEvent.Touch>(Assert.Single(crossed.Events));
        Assert.Empty(crossed.Invalid);
        Assert.Equal(0d, crossing.Parameter, ModelGrid.Model.Absolute);
        Assert.True(crossing.Other.Exists(static other => other is CurveEventOther.OnCurve { Domain.T0: var t } && Math.Abs(t - 16d) <= ModelGrid.Model.Absolute));
        Assert.InRange(crossing.OnCurve.DistanceTo(new Point3d(1, 2, 0)) + crossing.OnOther.DistanceTo(new Point3d(1, 2, 0)), 0d, ModelGrid.Model.Absolute);
    }

    [Fact]
    public Task BoxCrossingKeepsEachPointPairedWithItsCurveParameter()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (x, y, z) => {
            using Brep box = new Box(new BoundingBox(0, 0, 0, x, y, z)).ToBrep();
            using LineCurve through = new(new Point3d(-x, y / 3d, z / 4d), new Point3d(2d * x, y / 3d, z / 4d)) { Domain = new Interval(-7, 5) };
            CurveEvents crossed = await RhinoHost.RunAsync(new CurveCrossing.WithBrep(box).Run(ModelGrid.Model, through));
            Seq<(double Parameter, Point3d Point)> hits = crossed.Events.Choose(static found => found is CurveEvent.Touch touch ? Some((touch.Parameter, Point: touch.OnCurve)) : None).Strict();
            Assert.Equal(crossed.Events.Count, hits.Count);
            Assert.Collection(hits.OrderBy(static hit => hit.Parameter),
                entry => {
                    Assert.Equal(-3d, entry.Parameter, 4d * ModelGrid.Model.Absolute / x);
                    Assert.InRange(entry.Point.DistanceTo(new Point3d(0, y / 3d, z / 4d)), 0d, ModelGrid.Model.Absolute);
                },
                exit => {
                    Assert.Equal(1d, exit.Parameter, 4d * ModelGrid.Model.Absolute / x);
                    Assert.InRange(exit.Point.DistanceTo(new Point3d(x, y / 3d, z / 4d)), 0d, ModelGrid.Model.Absolute);
                });
        });

    // --- [MESH_INTERSECTIONS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task WithinMeshPairsIncludeOnlyTheCrossingSurfaces(bool fast) {
        using Mesh first = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
        using Mesh apart = Mesh.CreateFromBox(new BoundingBox(30, 30, 30, 40, 40, 40), 1, 1, 1);
        using Mesh crossing = Mesh.CreateFromBox(new BoundingBox(5, 4, 3, 15, 14, 13), 1, 1, 1);
        using Mesh contained = Mesh.CreateFromBox(new BoundingBox(1, 1, 1, 2, 2, 2), 1, 1, 1);
        Sets<Mesh> set = new Sets<Mesh>.Within([first, apart, crossing, contained]);
        IntersectingMeshPair pair = Assert.Single(await RhinoHost.RunAsync(new MeshPairs { Fast = fast }.Run(ModelGrid.Model, set)));
        Assert.Equal((0, 2), (pair.MeshIndexA, pair.MeshIndexB));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task BetweenMeshPairsPreserveTheTwoSetsIndexSpaces(bool fast) {
        using Mesh first = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
        using Mesh crossing = Mesh.CreateFromBox(new BoundingBox(5, 4, 3, 15, 14, 13), 1, 1, 1);
        using Mesh apart = Mesh.CreateFromBox(new BoundingBox(30, 30, 30, 40, 40, 40), 1, 1, 1);
        using Mesh contained = Mesh.CreateFromBox(new BoundingBox(1, 1, 1, 2, 2, 2), 1, 1, 1);
        IntersectingMeshPair pair = Assert.Single(await RhinoHost.RunAsync(new MeshPairs { Fast = fast }.Run(ModelGrid.Model, new Sets<Mesh>.Between([apart, first], [crossing, contained]))));
        Assert.Equal((1, 0), (pair.MeshIndexA, pair.MeshIndexB));
        Assert.False(await RhinoHost.RunAsync(new MeshPairs { Fast = fast }.Any(ModelGrid.Model, new Sets<Mesh>.Between([apart, first], [contained]))));
        Assert.True(await RhinoHost.RunAsync(new MeshPairs { Fast = fast }.Any(ModelGrid.Model, new Sets<Mesh>.Between([apart, first], [crossing]))));
    }

    [Fact]
    public async Task TransverseMeshIntersectionIsTheAnalyticLineSegment() {
        using Mesh horizontal = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(-4, 4), new Interval(-2, 2), 1, 1);
        using Mesh vertical = Mesh.CreateFromPlane(new Plane(new Point3d(1, 0, 0), Vector3d.YAxis, Vector3d.ZAxis), new Interval(-5, 5), new Interval(-3, 3), 1, 1);
        using MeshCrossingShapes crossed = await RhinoHost.RunAsync(new MeshCrossing().Run(ModelGrid.Model, new Sets<Mesh>.Between([horizontal], [vertical])));
        Polyline line = Assert.IsType<Polyline>(Assert.Single(crossed.Values).ToPolyline());
        Assert.Empty(crossed.Overlaps);
        Assert.True(crossed.OverlapMesh.IsNone);
        BoundingBox bounds = line.BoundingBox;
        Assert.InRange(bounds.Min.DistanceTo(new Point3d(1, -2, 0)) + bounds.Max.DistanceTo(new Point3d(1, 2, 0)), 0d, ModelGrid.Model.Absolute);
        Assert.Equal(4d, line.Length, ModelGrid.Model.Absolute);
    }

    // --- [PROJECTIONS]

    [Fact]
    public Task OrthogonalProjectionDropsOnlyTheCoordinateNormalToThePlane()
        => ModelGrid.Point.Select(ModelGrid.Coordinate).SampleAsync(static async (point, height) => {
            Plane plane = new(new Point3d(0, 0, height), Vector3d.ZAxis);
            (Point3d projected, int index) = Assert.Single(await RhinoHost.RunAsync(new Projection.OnPlane(plane).Points(ModelGrid.Model, [point])));
            Assert.Equal(0, index);
            Assert.InRange(projected.DistanceTo(new Point3d(point.X, point.Y, height)), 0d, ModelGrid.Model.Absolute);
        });

    [Fact]
    public Task ObliquePlaneProjectionPreservesOrderAndMovesAlongTheSpecifiedDirection()
        => ModelGrid.Point.Select(ModelGrid.Coordinate, ModelGrid.Size).SampleAsync(static async (origin, height, step) => {
            Seq<Point3d> points = [new(origin.X, origin.Y, height + step), new(origin.X + step, origin.Y - step, height - 2 * step)];
            Plane plane = new(new Point3d(0, 0, height), Vector3d.ZAxis);
            Seq<(Point3d Point, int Source)> projected = await RhinoHost.RunAsync(new Projection.OnPlane(plane) { Along = Some(new Vector3d(3, -2, -1)) }.Points(ModelGrid.Model, points));
            Assert.Collection(projected,
                first => {
                    Assert.Equal(0, first.Source);
                    Assert.InRange(first.Point.DistanceTo(new Point3d(origin.X + 3 * step, origin.Y - 2 * step, height)), 0d, ModelGrid.Model.Absolute);
                },
                second => {
                    Assert.Equal(1, second.Source);
                    Assert.InRange(second.Point.DistanceTo(new Point3d(origin.X - 5 * step, origin.Y + 3 * step, height)), 0d, ModelGrid.Model.Absolute);
                });
        });

    [Theory]
    [InlineData(1, 0)]
    [InlineData(0, 0)]
    public async Task NoProjectionExistsAlongAPlaneParallelOrZeroVector(double x, double y) {
        Projection target = new Projection.OnPlane(Plane.WorldXY) { Along = Some(new Vector3d(x, y, 0)) };
        Fault<RhinoReason> fault = (await RhinoHost.RunSafeAsync(target.Points(ModelGrid.Model, [new Point3d(1, 2, 3)]))).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Invalid, fault.Reason);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ProjectedPointsRetainSourceIndicesWhenAProjectionMisses(bool ontoMesh) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using Brep brep = surface.ToBrep();
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        Projection target = ontoMesh ? new Projection.OnMeshes([mesh], -Vector3d.ZAxis) : new Projection.OnBreps([brep], -Vector3d.ZAxis);
        Seq<(Point3d Point, int Source)> hits = await RhinoHost.RunAsync(target.Points(ModelGrid.Model, [new Point3d(2, 3, 9), new Point3d(20, 14, 9), new Point3d(6, 7, 18)]));
        Assert.Collection(hits.OrderBy(static hit => hit.Source),
            static first => {
                Assert.Equal(0, first.Source);
                Assert.InRange(first.Point.DistanceTo(new Point3d(2, 3, 0)), 0d, ModelGrid.Model.Absolute);
            },
            static third => {
                Assert.Equal(2, third.Source);
                Assert.InRange(third.Point.DistanceTo(new Point3d(6, 7, 0)), 0d, ModelGrid.Model.Absolute);
            });
    }

    [Fact]
    public async Task ProjectedPlaneCurvesRetainSourceProvenanceWithoutMutatingTheInput() {
        using LineCurve first = new(new Point3d(1, 2, 3), new Point3d(4, 5, 6));
        using LineCurve second = new(new Point3d(-2, 8, 7), new Point3d(4, 9, 11));
        using ProjectedCurves projected = await RhinoHost.RunAsync(new Projection.OnPlane(Plane.WorldXY).Run(ModelGrid.Model, [first, second]));
        Assert.Empty(projected.Targets);
        Assert.Equal(Seq(Seq(0), Seq(1)), projected.Sources);
        Assert.Collection(projected.Values,
            static a => Assert.InRange(a.PointAtStart.DistanceTo(new Point3d(1, 2, 0)) + a.PointAtEnd.DistanceTo(new Point3d(4, 5, 0)), 0d, ModelGrid.Model.Absolute),
            static b => Assert.InRange(b.PointAtStart.DistanceTo(new Point3d(-2, 8, 0)) + b.PointAtEnd.DistanceTo(new Point3d(4, 9, 0)), 0d, ModelGrid.Model.Absolute));
        Assert.Equal(new Point3d(1, 2, 3), first.PointAtStart);
        Assert.Equal(new Point3d(4, 9, 11), second.PointAtEnd);
    }

    // --- [RAYS]

    [Fact]
    public async Task RayReflectsOffAMeshFaceOntoASurfaceAtTheNearestHit() {
        using Mesh floor = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(-50, 50), new Interval(-50, 50), 1, 1);
        using PlaneSurface ceiling = new(new Plane(new Point3d(0, 0, 5), Vector3d.ZAxis), new Interval(-50, 50), new Interval(-50, 50));
        Seq<RayHit> path = Assert.Single(await RhinoHost.RunAsync(new RayCast(IterableNE.create(new Ray3d(new Point3d(0, 0, 4), new Vector3d(1, 0, -1)))) { Reflections = 2 }
            .Run(ModelGrid.Model, [floor, ceiling])));
        Assert.Collection(path,
            first => {
                Assert.Equal(0, first.Target);
                Assert.InRange(first.Point.DistanceTo(new Point3d(4, 0, 0)), 0d, ModelGrid.Model.Absolute);
            },
            second => {
                Assert.Equal(1, second.Target);
                Assert.InRange(second.Point.DistanceTo(new Point3d(9, 0, 5)), 0d, ModelGrid.Model.Absolute);
                Assert.Equal(Math.Sqrt(32d) + Math.Sqrt(50d), second.Distance, ModelGrid.Model.Absolute);
            });
    }

    // --- [SEARCH]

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
    public async Task LargeSearchPreservesTheFirstAndLastInsertedBoxIdentifiers() {
        const int Count = 100_000;
        Seq<BoundingBox> boxes = toSeq(Enumerable.Range(0, Count).Select(static index => new BoundingBox(index * 2d, 0d, 0d, index * 2d + 1d, 1d, 1d)));
        const double Last = 2d * (Count - 1);
        Seq<Seq<int>> hits = await RhinoHost.RunAsync(Search.Within(boxes, [
            new Sphere(new Point3d(Last + 0.5d, 0.5d, 0.5d), 0.25d),
            new BoundingBox(-0.5d, -0.5d, -0.5d, 0.5d, 0.5d, 0.5d),
            new Sphere(new Point3d(Last + 2d, 0.5d, 0.5d), 0.25d),
        ]));
        Assert.Collection(hits, static row => Assert.Equal(Seq(Count - 1), row), static row => Assert.Equal(Seq(0), row), static row => Assert.Empty(row));
    }

    [Fact]
    public async Task EmptyTreeStillProducesOneResultPerQuery() {
        Seq<Seq<int>> hits = await RhinoHost.RunAsync(Search.Within([], [
            new BoundingBox(0, 0, 0, 5, 5, 5),
            new Sphere(Point3d.Origin, 3),
        ]));
        Assert.Collection(hits, static row => Assert.Empty(row), static row => Assert.Empty(row));
    }
}
