using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino.Geometry.Intersect;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class IntersectionsAndSearchTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task APlaneCrossingATrimmedFaceStopsAtBothSidesOfTheHoleInEitherOperandOrder(bool reverse) {
        using ArcCurve outer = new(new Circle(Plane.WorldXY, 5d));
        using ArcCurve hole = new(new Circle(Plane.WorldXY, 2d));
        using Brep annulus = Assert.Single(Brep.CreatePlanarBreps([outer, hole], ModelGrid.Model.Absolute));
        using PlaneSurface cutter = new(Plane.WorldYZ, new Interval(-8, 8), new Interval(-3, 3));
        BrepFace face = Assert.Single(annulus.Faces);
        ShapeCrossing crossing = new(reverse ? face : cutter);
        using CrossingShapes result = await RhinoHost.RunAsync(crossing.Run(ModelGrid.Model, reverse ? cutter : face));
        Assert.Collection(result.Values.OrderBy(static curve => curve.GetBoundingBox(accurate: true).Min.Y),
            static negative => {
                Assert.Equal(3d, negative.GetLength(), ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(0, -3.5, 0), negative.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);
            },
            static positive => {
                Assert.Equal(3d, positive.GetLength(), ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(0, 3.5, 0), positive.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);
            });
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
                    RhinoHost.PointsClose(new Point3d(0, y / 3d, z / 4d), entry.Point, ModelGrid.Model.Absolute);
                },
                exit => {
                    Assert.Equal(1d, exit.Parameter, 4d * ModelGrid.Model.Absolute / x);
                    RhinoHost.PointsClose(new Point3d(x, y / 3d, z / 4d), exit.Point, ModelGrid.Model.Absolute);
                });
        });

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
    public Task ObliquePlaneProjectionPreservesOrderAndMovesAlongTheSpecifiedDirection()
        => ModelGrid.Point.Select(ModelGrid.Coordinate, ModelGrid.Size).SampleAsync(static async (origin, height, step) => {
            Seq<Point3d> points = [new(origin.X, origin.Y, height + step), new(origin.X + step, origin.Y - step, height - 2 * step)];
            Plane plane = new(new Point3d(0, 0, height), Vector3d.ZAxis);
            Seq<(Point3d Point, int Source)> projected = await RhinoHost.RunAsync(new Projection.OnPlane(plane) { Along = Some(new Vector3d(3, -2, -1)) }.Points(ModelGrid.Model, points));
            Assert.Collection(projected,
                first => {
                    Assert.Equal(0, first.Source);
                    RhinoHost.PointsClose(new Point3d(origin.X + 3 * step, origin.Y - 2 * step, height), first.Point, ModelGrid.Model.Absolute);
                },
                second => {
                    Assert.Equal(1, second.Source);
                    RhinoHost.PointsClose(new Point3d(origin.X - 5 * step, origin.Y + 3 * step, height), second.Point, ModelGrid.Model.Absolute);
                });
        });

    [Theory]
    [InlineData(1, 0)]
    [InlineData(0, 0)]
    public async Task NoProjectionExistsAlongAPlaneParallelOrZeroVector(double x, double y) {
        Projection target = new Projection.OnPlane(Plane.WorldXY) { Along = Some(new Vector3d(x, y, 0)) };
        _ = await Expect.FailReasonAsync(target.Points(ModelGrid.Model, [new Point3d(1, 2, 3)]), RhinoReason.Invalid);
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
                RhinoHost.PointsClose(new Point3d(2, 3, 0), first.Point, ModelGrid.Model.Absolute);
            },
            static third => {
                Assert.Equal(2, third.Source);
                RhinoHost.PointsClose(new Point3d(6, 7, 0), third.Point, ModelGrid.Model.Absolute);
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
            static a => {
                RhinoHost.PointsClose(new Point3d(1, 2, 0), a.PointAtStart, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(4, 5, 0), a.PointAtEnd, ModelGrid.Model.Absolute);
            },
            static b => {
                RhinoHost.PointsClose(new Point3d(-2, 8, 0), b.PointAtStart, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(4, 9, 0), b.PointAtEnd, ModelGrid.Model.Absolute);
            });
        Assert.Equal(new Point3d(1, 2, 3), first.PointAtStart);
        Assert.Equal(new Point3d(4, 9, 11), second.PointAtEnd);
    }

    [Fact]
    public async Task RayReflectsOffAMeshFaceOntoASurfaceAtTheNearestHit() {
        using Mesh floor = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(-50, 50), new Interval(-50, 50), 1, 1);
        using PlaneSurface ceiling = new(new Plane(new Point3d(0, 0, 5), Vector3d.ZAxis), new Interval(-50, 50), new Interval(-50, 50));
        Ray3d falling = new(new Point3d(0, 0, 4), new Vector3d(1, 0, -1));
        Ray3d miss = new(new Point3d(64, 0, 4), Vector3d.ZAxis);
        Ray3d rising = new(new Point3d(0, 0, 4), new Vector3d(-1, 0, 1));
        RayCast cast = new(IterableNE.create(falling, miss, rising)) { Reflections = 2 };
        Seq<Seq<RayHit>> paths = await RhinoHost.RunAsync(cast.Run(ModelGrid.Model, [floor, ceiling]));
        Assert.Equal(3, paths.Count);
        Assert.Empty(paths[1]);
        Assert.Collection(paths[0],
            static first => {
                Assert.Equal(0, first.Target);
                ComponentIndex face = Assert.Single(first.Component.ToSeq());
                Assert.Equal((ComponentIndexType.MeshFace, 0), (face.ComponentIndexType, face.Index));
                RhinoHost.PointsClose(new Point3d(4, 0, 0), first.Point, ModelGrid.Model.Absolute);
                Assert.Equal(Math.Sqrt(32d), first.Distance, ModelGrid.Model.Absolute);
            },
            static second => {
                Assert.Equal(1, second.Target);
                RhinoHost.PointsClose(new Point3d(9, 0, 5), second.Point, ModelGrid.Model.Absolute);
                Assert.Equal(Math.Sqrt(32d) + Math.Sqrt(50d), second.Distance, ModelGrid.Model.Absolute);
            });
        Assert.Collection(paths[2],
            static first => RhinoHost.PointsClose(new Point3d(-1, 0, 5), first.Point, ModelGrid.Model.Absolute),
            static second => RhinoHost.PointsClose(new Point3d(-6, 0, 0), second.Point, ModelGrid.Model.Absolute));
    }

    [Fact]
    public async Task AnOverlapKeepsBothParameterDomainsAndRemainsSelectableInsideTheSpan() {
        using LineCurve first = new(new Line(Point3d.Origin, new Point3d(10, 0, 0)), 7d, 27d);
        using LineCurve second = new(new Line(new Point3d(2, 0, 0), new Point3d(8, 0, 0)), -9d, -3d);
        CurveEvents events = await RhinoHost.RunAsync(new CurveCrossing.WithCurve(second).Run(ModelGrid.Model, first));
        Point3d query = new(5, 1, 0);
        CurveEvent.Overlap span = Assert.IsType<CurveEvent.Overlap>(events.Nearest(query, Some(new Interval(16, 18))).ThrowIfFail());
        CurveEventOther.OnCurve other = Assert.IsType<CurveEventOther.OnCurve>(Assert.Single(span.Other.ToSeq()));
        Assert.Equal(11d, span.Domain.T0, ModelGrid.Model.Absolute);
        Assert.Equal(23d, span.Domain.T1, ModelGrid.Model.Absolute);
        Assert.Equal(-9d, other.Domain.T0, ModelGrid.Model.Absolute);
        Assert.Equal(-3d, other.Domain.T1, ModelGrid.Model.Absolute);
        _ = Expect.FailedReason(events.Nearest(query, Some(new Interval(8, 10))), RhinoReason.Missing);
    }

    [Fact]
    public void EqualSphereIntersectionsLieOnThePerpendicularBisectorAndBothShells()
        => ModelGrid.Point.Select(ModelGrid.Size).Sample(static (center, scale) => {
            Point3d other = center + scale * new Vector3d(2, 4, 4);
            AnalyticCrossing.SphereSphere pair = new(new Sphere(center, 5d * scale), new Sphere(other, 5d * scale));
            Circle circle = Assert.IsType<CrossingShape.Circular>(Assert.Single(pair.Run(ModelGrid.Model).ThrowIfFail())).Value;
            RhinoHost.PointsClose(center + 0.5d * (other - center), circle.Center, ModelGrid.Model.Absolute);
            Assert.Equal(4d * scale, circle.Radius, ModelGrid.Model.Absolute);
            Assert.Equal(1, Math.Abs(circle.Normal.IsParallelTo(other - center, ModelGrid.Model.Angle)));
        });

    [Fact]
    public async Task ARepeatedMeshCannotClashWithItselfOrDuplicateAnotherContact() {
        using Mesh first = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
        using Mesh crossing = Mesh.CreateFromBox(new BoundingBox(5, 4, 3, 15, 14, 13), 1, 1, 1);
        MeshClashes contact = new(0.1d) { MaximumEvents = 8 };
        MeshClash hit = Assert.Single(await RhinoHost.RunAsync(contact.Run(ModelGrid.Model, new Sets<Mesh>.Within([first, crossing, first]))));
        Assert.NotSame(hit.MeshA, hit.MeshB);
        Assert.Contains(first, new[] { hit.MeshA, hit.MeshB });
        Assert.Contains(crossing, new[] { hit.MeshA, hit.MeshB });
    }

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
    public async Task EmptyTreeStillProducesOneResultPerQuery() {
        Seq<Seq<int>> hits = await RhinoHost.RunAsync(Search.Within([], [
            new BoundingBox(0, 0, 0, 5, 5, 5),
            new Sphere(Point3d.Origin, 3),
        ]));
        Assert.Collection(hits, static row => Assert.Empty(row), static row => Assert.Empty(row));
    }
}
