using CsCheck;
using Rasm.Rhino.Modeling.Intersections;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;
using Xunit;

namespace Rasm.Rhino.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class IntersectionsAndSearchTests {

    // --- [CURVE_CROSSINGS]

    [Fact]
    public async Task ValidatedCrossingRetainsBothCurveParametersAndTheValidationResult() {
        using LineCurve horizontal = new(new Point3d(-3, 2, 0), new Point3d(9, 2, 0)) { Domain = new Interval(-4, 8) };
        using LineCurve vertical = new(new Point3d(1, -4, 0), new Point3d(1, 4, 0)) { Domain = new Interval(10, 18) };
        (Seq<IntersectionEvent> events, Seq<int> invalid, _) = await RhinoHost.RunAsync(CurveCrossings.Validated(() => (
            Intersection.CurveCurveValidate(horizontal, vertical, ModelGrid.Model.Absolute, ModelGrid.Model.Absolute, out int[] rejected, out TextLog log), rejected, log)));
        IntersectionEvent crossing = Assert.Single(events);
        Assert.Empty(invalid);
        Assert.True(crossing.IsPoint);
        Assert.Equal(0d, crossing.ParameterA, ModelGrid.Model.Absolute);
        Assert.Equal(16d, crossing.ParameterB, ModelGrid.Model.Absolute);
        Assert.InRange(crossing.PointA.DistanceTo(new Point3d(1, 2, 0)) + crossing.PointB.DistanceTo(new Point3d(1, 2, 0)), 0d, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task CollinearOverlapRetainsTheDistinctParameterIntervals() {
        using LineCurve outer = new(new Point3d(0, 0, 0), new Point3d(16, 0, 0)) { Domain = new Interval(-8, 8) };
        using LineCurve inner = new(new Point3d(3, 0, 0), new Point3d(11, 0, 0)) { Domain = new Interval(20, 28) };
        IntersectionEvent overlap = Assert.Single(await RhinoHost.RunAsync(CurveCrossings.Of(() => Intersection.CurveCurve(outer, inner, ModelGrid.Model.Absolute, ModelGrid.Model.Absolute))));
        Assert.True(overlap.IsOverlap);
        Assert.Equal(-5d, overlap.OverlapA.T0, ModelGrid.Model.Absolute);
        Assert.Equal(3d, overlap.OverlapA.T1, ModelGrid.Model.Absolute);
        Assert.Equal(20d, overlap.OverlapB.T0, ModelGrid.Model.Absolute);
        Assert.Equal(28d, overlap.OverlapB.T1, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task DisjointCurvesHaveNoCrossingEvents() {
        using LineCurve first = new(Point3d.Origin, new Point3d(10, 0, 0));
        using LineCurve second = new(new Point3d(0, 3, 0), new Point3d(10, 3, 0));
        Assert.Empty(await RhinoHost.RunAsync(CurveCrossings.Of(() => Intersection.CurveCurve(first, second, ModelGrid.Model.Absolute, ModelGrid.Model.Absolute))));
    }

    [Fact]
    public Task BoxCrossingKeepsEachPointPairedWithItsCurveParameter() =>
        ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (x, y, z) => {
            using Brep box = new Box(new BoundingBox(0, 0, 0, x, y, z)).ToBrep();
            using LineCurve through = new(new Point3d(-x, y / 3d, z / 4d), new Point3d(2d * x, y / 3d, z / 4d)) { Domain = new Interval(-7, 5) };
            (Seq<Curve> overlaps, Seq<(double Parameter, Point3d Point)> hits) = await RhinoHost.RunAsync(CurveCrossings.CurveBrep(ModelGrid.Model, through, box));
            overlaps.Iter(static curve => curve.Dispose());
            Assert.Empty(overlaps);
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
        IntersectingMeshPair pair = Assert.Single(await RhinoHost.RunAsync(MeshIntersections.Pairs(ModelGrid.Model, set, fast)));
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
        IntersectingMeshPair pair = Assert.Single(await RhinoHost.RunAsync(MeshIntersections.Pairs(ModelGrid.Model, new Sets<Mesh>.Between([apart, first], [crossing, contained]), fast)));
        Assert.Equal((1, 0), (pair.MeshIndexA, pair.MeshIndexB));
        Assert.False(await RhinoHost.RunAsync(MeshIntersections.Intersects(ModelGrid.Model, new Sets<Mesh>.Between([apart, first], [contained]), fast)));
        Assert.True(await RhinoHost.RunAsync(MeshIntersections.Intersects(ModelGrid.Model, new Sets<Mesh>.Between([apart, first], [crossing]), fast)));
    }

    [Fact]
    public async Task TransverseMeshIntersectionIsTheAnalyticLineSegment() {
        using Mesh horizontal = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(-4, 4), new Interval(-2, 2), 1, 1);
        using Mesh vertical = Mesh.CreateFromPlane(new Plane(new Point3d(1, 0, 0), Vector3d.YAxis, Vector3d.ZAxis), new Interval(-5, 5), new Interval(-3, 3), 1, 1);
        MeshCrossings crossed = await RhinoHost.RunAsync(MeshIntersections.MeshMesh(ModelGrid.Model, new Sets<Mesh>.Between([horizontal], [vertical]), overlaps: false, overlapMesh: false, None));
        Polyline line = Assert.Single(crossed.Polylines);
        Assert.Empty(crossed.Overlaps);
        Assert.True(crossed.OverlapMesh.IsNone);
        BoundingBox bounds = line.BoundingBox;
        Assert.InRange(bounds.Min.DistanceTo(new Point3d(1, -2, 0)) + bounds.Max.DistanceTo(new Point3d(1, 2, 0)), 0d, ModelGrid.Model.Absolute);
        Assert.Equal(4d, line.Length, ModelGrid.Model.Absolute);
    }

    // --- [PROJECTIONS]

    [Fact]
    public Task OrthogonalProjectionDropsOnlyTheCoordinateNormalToThePlane() =>
        ModelGrid.Point.Select(ModelGrid.Coordinate).SampleAsync(static async (point, height) => {
            Plane plane = new(new Point3d(0, 0, height), Vector3d.ZAxis);
            (Point3d projected, int index) = Assert.Single(await RhinoHost.RunAsync(TargetProjections.Points(ModelGrid.Model, new ProjectionTargets.OnPlane(plane, None), [point])));
            Assert.Equal(0, index);
            Assert.InRange(projected.DistanceTo(new Point3d(point.X, point.Y, height)), 0d, ModelGrid.Model.Absolute);
        });

    [Fact]
    public Task ObliquePlaneProjectionPreservesOrderAndMovesAlongTheSpecifiedDirection() =>
        ModelGrid.Point.Select(ModelGrid.Coordinate, ModelGrid.Size).SampleAsync(static async (origin, height, step) => {
            Seq<Point3d> points = [new(origin.X, origin.Y, height + step), new(origin.X + step, origin.Y - step, height - (2 * step))];
            Plane plane = new(new Point3d(0, 0, height), Vector3d.ZAxis);
            Seq<(Point3d Point, int Index)> projected = await RhinoHost.RunAsync(TargetProjections.Points(ModelGrid.Model, new ProjectionTargets.OnPlane(plane, Some(new Vector3d(3, -2, -1))), points));
            Assert.Collection(projected,
                first => {
                    Assert.Equal(0, first.Index);
                    Assert.InRange(first.Point.DistanceTo(new Point3d(origin.X + (3 * step), origin.Y - (2 * step), height)), 0d, ModelGrid.Model.Absolute);
                },
                second => {
                    Assert.Equal(1, second.Index);
                    Assert.InRange(second.Point.DistanceTo(new Point3d(origin.X - (5 * step), origin.Y + (3 * step), height)), 0d, ModelGrid.Model.Absolute);
                });
        });

    [Theory]
    [InlineData(1, 0)]
    [InlineData(0, -1)]
    [InlineData(0, 0)]
    public async Task NoProjectionExistsAlongAPlaneParallelOrZeroVector(double x, double y) {
        ProjectionTargets target = new ProjectionTargets.OnPlane(Plane.WorldXY, Some(new Vector3d(x, y, 0)));
        Fault<RhinoReason> fault = Expect<Fault<RhinoReason>>.Failed(await RhinoHost.RunSafeAsync(TargetProjections.Points(ModelGrid.Model, target, [new Point3d(1, 2, 3)])));
        Assert.Equal(RhinoReason.Invalid, fault.Reason);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ProjectedPointsRetainSourceIndicesWhenAProjectionMisses(bool ontoMesh) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using Brep brep = surface.ToBrep();
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 1, 1);
        ProjectionTargets target = ontoMesh ? new ProjectionTargets.OnMeshes([mesh], -Vector3d.ZAxis) : new ProjectionTargets.OnBreps([brep], -Vector3d.ZAxis);
        Seq<(Point3d Point, int Index)> hits = await RhinoHost.RunAsync(TargetProjections.Points(ModelGrid.Model, target,
            [new Point3d(2, 3, 9), new Point3d(20, 14, 9), new Point3d(6, 7, 18)]));
        Assert.Collection(hits.OrderBy(static hit => hit.Index),
            static first => {
                Assert.Equal(0, first.Index);
                Assert.InRange(first.Point.DistanceTo(new Point3d(2, 3, 0)), 0d, ModelGrid.Model.Absolute);
            },
            static third => {
                Assert.Equal(2, third.Index);
                Assert.InRange(third.Point.DistanceTo(new Point3d(6, 7, 0)), 0d, ModelGrid.Model.Absolute);
            });
    }

    [Fact]
    public async Task ProjectedPlaneCurvesRetainSourceProvenanceWithoutMutatingTheInput() {
        using LineCurve first = new(new Point3d(1, 2, 3), new Point3d(4, 5, 6));
        using LineCurve second = new(new Point3d(-2, 8, 7), new Point3d(4, 9, 11));
        Seq<(Curve Curve, Option<int> Source, Option<int> Target)> projected = await RhinoHost.RunAsync(TargetProjections.Curves(ModelGrid.Model, new ProjectionTargets.OnPlane(Plane.WorldXY, None), [first, second], loose: false));
        Assert.Collection(projected,
            static a => {
                using Curve curve = a.Curve;
                Assert.Equal((Some(0), Option<int>.None), (a.Source, a.Target));
                Assert.InRange(curve.PointAtStart.DistanceTo(new Point3d(1, 2, 0)) + curve.PointAtEnd.DistanceTo(new Point3d(4, 5, 0)), 0d, ModelGrid.Model.Absolute);
            },
            static b => {
                using Curve curve = b.Curve;
                Assert.Equal((Some(1), Option<int>.None), (b.Source, b.Target));
                Assert.InRange(curve.PointAtStart.DistanceTo(new Point3d(-2, 8, 0)) + curve.PointAtEnd.DistanceTo(new Point3d(4, 9, 0)), 0d, ModelGrid.Model.Absolute);
            });
        Assert.Equal(new Point3d(1, 2, 3), first.PointAtStart);
        Assert.Equal(new Point3d(4, 9, 11), second.PointAtEnd);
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
        Seq<(int A, int B)> overlaps = await RhinoHost.RunAsync(Search.Overlaps(new Sets<BoundingBox>.Between(first, second), tolerance));
        (int, int)[] expected = within ? [(1, 0), (1, 1)] : [(1, 0)];
        Assert.Equal(expected, overlaps.OrderBy(static pair => pair.A).ThenBy(static pair => pair.B));
    }

    [Fact]
    public async Task WithinSearchReportsEachDistinctOverlappingPairOnce() {
        Seq<BoundingBox> boxes = [
            new BoundingBox(10, 10, 10, 14, 14, 14),
            new BoundingBox(0, 0, 0, 5, 5, 5),
            new BoundingBox(12, 11, 13, 15, 17, 15),
            new BoundingBox(4, 1, 1, 6, 4, 4),
        ];
        Seq<(int A, int B)> overlaps = await RhinoHost.RunAsync(Search.Overlaps(new Sets<BoundingBox>.Within(boxes), ModelGrid.Model.Absolute));
        Assert.Equal(Seq((0, 2), (1, 3)),  overlaps.Select(static pair => (Math.Min(pair.A, pair.B), Math.Max(pair.A, pair.B))).Order());
    }

    [Fact]
    public Task BoxAndSphereQueriesKeepTheirOwnRowsIncludingAnEmptyRegion() =>
        ModelGrid.Size.SampleAsync(static async size => {
            Seq<BoundingBox> boxes = [
                new BoundingBox(0, 0, 0, size, size, size),
                new BoundingBox(2 * size, 2 * size, 0, 3 * size, 3 * size, size),
                new BoundingBox(2 * size, 0, 0, 3 * size, size, size),
            ];
            Seq<Seq<int>> hits = await RhinoHost.RunAsync(Search.Within(boxes, [
                (SearchRegion)new BoundingBox(-size, -size, -size, 2.5 * size, 2.5 * size, size),
                (SearchRegion)new Sphere(Point3d.Origin, 2.5 * size),
                (SearchRegion)new BoundingBox(-5 * size, -5 * size, -5 * size, -4 * size, -4 * size, -4 * size),
            ]));
            Assert.Collection(hits,
                static row => Assert.Equal(Seq(0, 1, 2), row.Order()),
                static row => Assert.Equal(Seq(0, 2), row.Order()),
                static row => Assert.Empty(row));
        });

    [Fact]
    public async Task EmptyTreeStillProducesOneResultPerQuery() {
        Seq<Seq<int>> hits = await RhinoHost.RunAsync(Search.Within([], [
            (SearchRegion)new BoundingBox(0, 0, 0, 5, 5, 5),
            (SearchRegion)new Sphere(Point3d.Origin, 3),
        ]));
        Assert.Collection(hits, static row => Assert.Empty(row), static row => Assert.Empty(row));
    }
}
