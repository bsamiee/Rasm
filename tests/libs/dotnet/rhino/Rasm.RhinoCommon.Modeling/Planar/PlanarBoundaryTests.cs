using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Planar;
using Rhino;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Modeling.Tests.Planar;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlanarBoundaryTests {

    // --- [ENCLOSURES]

    [Fact]
    public Task AnObliqueRectangleKeepsItsAreaAndWidthInTheRequestedPlane()
        => ModelGrid.Frame.Select(ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (plane, length, shortSide) => {
            double longSide = length + shortSide;
            Point3d[] corners = [plane.PointAt(-3, 2), plane.PointAt(longSide - 3, 2), plane.PointAt(longSide - 3, shortSide + 2), plane.PointAt(-3, shortSide + 2)];
            PlanarSubject input = new(plane) { Points = [corners[2], corners[0], plane.PointAt(longSide / 2d - 3d, shortSide / 2d + 2d), corners[3], corners[1]] };
            (Line diameter, Line _, PlanarEnclosure enclosure) = await RhinoHost.RunAsync(PlanarEnclosure.LeastWidth(ModelGrid.Model, input));
            Rectangle3d bounds = Assert.IsType<PlanarEnclosure.Rectangle>(enclosure).Bounds;
            Assert.Equal(longSide * shortSide, bounds.Area, 2d * (longSide + shortSide) * ModelGrid.Model.Absolute);
            Assert.Equal(shortSide, diameter.Length, ModelGrid.Model.Absolute);
            Assert.All(corners, corner => RhinoHost.PointsClose(corner, Enumerable.Range(0, 4).Select(bounds.Corner).MinBy(corner.DistanceTo), ModelGrid.Model.Absolute));
        });

    [Fact]
    public async Task CollinearPointsEncloseOnlyTheirExtremeSegment() {
        Plane plane = new(new Point3d(5, -7, 3), Vector3d.YAxis, Vector3d.ZAxis);
        Point3d start = plane.PointAt(-2, 4);
        Point3d end = plane.PointAt(9, 4);
        PlanarSubject input = new(plane) { Points = [plane.PointAt(0, 4), end, start, plane.PointAt(3, 4)] };
        Line line = Assert.IsType<PlanarEnclosure.Segment>(await RhinoHost.RunAsync(PlanarEnclosure.LeastArea(ModelGrid.Model, input))).Line;
        Assert.Equal(11d, line.Length, ModelGrid.Model.Absolute);
        Assert.Contains(start, new[] { line.From, line.To });
        Assert.Contains(end, new[] { line.From, line.To });
    }

    [Fact]
    public Task TheSmallestEnclosingTriangleOfATriangularScanKeepsItsThreeExtremePoints()
        => Gen.Int[3, 20].Select(Gen.Int[2, 16], ModelGrid.Point).SampleAsync(static async (width, height, origin) => {
            Plane plane = new(origin, Vector3d.YAxis, Vector3d.ZAxis);
            Point3d east = plane.PointAt(width, 0);
            Point3d north = plane.PointAt(0, height);
            PlanarSubject scan = new(plane) { Points = [plane.PointAt(width / 4d, height / 3d), east, origin, north] };
            Triangle3d triangle = Assert.IsType<PlanarEnclosure.Triangle>(await RhinoHost.RunAsync(PlanarEnclosure.LeastTriangle(ModelGrid.Model, scan))).Bounds;
            Assert.Equal(width * height / 2d, triangle.Area, 2d * (width + height) * ModelGrid.Model.Absolute);
            Assert.All(Seq(origin, east, north), point => Assert.Contains(Seq(triangle.A, triangle.B, triangle.C),
                vertex => vertex.DistanceTo(point) <= ModelGrid.Model.Absolute));
        });

    // --- [CELLS]

    [Fact]
    public async Task CoincidentSitesReportTheRepeatedInputBeforeClippingCanDropItsCell() {
        PlanarSubject sites = new(Plane.WorldXY) { Points = [new(2, 3, 0), new(7, 1, 0), new(2, 3, 0)] };
        PlanarBoundary.Cells cells = new(new Interval(0, 10), new Interval(0, 6));
        Fault<RhinoReason> repeated = await Expect.FailReasonAsync(cells.Run(ModelGrid.Model, sites), RhinoReason.Repeated);
        Assert.Equal(Some(2), repeated.Index);
    }

    [Fact]
    public async Task InvalidClippingCoordinatesAreRejectedAsFrameBounds() {
        Interval width = new(RhinoMath.UnsetValue, 10d);
        Interval height = new(0d, 6d);
        PlanarSubject sites = new(Plane.WorldXY) { Points = [new(2, 3, 0), new(8, 3, 0)] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new PlanarBoundary.Cells(width, height).Run(ModelGrid.Model, sites), RhinoReason.Invalid);
        Assert.Equal((width, height), Assert.IsType<(Interval, Interval)>(fault.Subject));
    }

    [Fact]
    public async Task SiteOutsideTheClippingFrameIsRejectedAtItsIndex() {
        Fault<RhinoReason> fault = (await RhinoHost.RunSafeAsync(new PlanarBoundary.Cells(new Interval(0d, 10d), new Interval(0d, 6d))
                .Run(ModelGrid.Model, new PlanarSubject(Plane.WorldXY) { Points = [new(2, 3, 0), new(10d + ModelGrid.Model.Absolute, 3, 0)] })))
            .RequireFailure()
            .Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
    }

    [Fact]
    public Task ClippedVoronoiAreasFollowTheBisectorEvenWhenSitesArriveRightToLeft()
        => Gen.Int[1, 4].Select(Gen.Int[6, 10], Gen.Bool).SampleAsync(static async (left, right, reversed) => {
            Point3d west = new(left, 3, 0);
            Point3d east = new(right, 3, 0);
            PlanarSubject sites = new(Plane.WorldXY) { Points = reversed ? [east, west] : [west, east] };
            using Shapes<Curve> diagram = await RhinoHost.RunAsync(new PlanarBoundary.Cells(new Interval(0, 10), new Interval(0, 6)).Run(ModelGrid.Model, sites));
            Assert.Equal(sites.Points.Count, diagram.Values.Count);
            double middle = (left + right) / 2d;
            Assert.All(diagram.Values, (cell, index) => {
                using AreaMassProperties mass = AreaMassProperties.Compute(cell) ?? throw NotNullException.ForNullValue();
                Assert.NotNull(mass);
                Interval span = sites.Points[index] == west ? new Interval(0, middle) : new Interval(middle, 10);
                Assert.Equal(6d * span.Length, mass.Area, 2d * (6d + span.Length) * ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(span.Mid, 3, 0), mass.Centroid, ModelGrid.Model.Absolute);
            });
        });

    // --- [CONCAVE_BOUNDARIES]

    [Theory]
    [InlineData(-double.Epsilon)]
    [InlineData(1.0000000000000002)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task ConcaveRatioOutsideUnitIntervalIsOutOfRange(double ratio)
        => Assert.Equal(RhinoReason.OutOfRange, (await RhinoHost.RunSafeAsync(new PlanarBoundary.Concave(new ConcaveCriterion.EdgeLengthRatio(ratio))
                .Run(ModelGrid.Model, new PlanarSubject(Plane.WorldXY) { Points = [new(1, 1, 0), new(8, 1, 0), new(8, 5, 0), new(1, 5, 0)] })))
            .RequireFailure()
            .Single<Fault<RhinoReason>>()
            .Reason);

    // --- [INSCRIBED_CIRCLES]

    [Fact]
    public async Task InscribedCircleAvoidsTheHoleAndTouchesBothBoundaries() {
        Plane plane = new(new Point3d(12, -7, 4), Vector3d.ZAxis, Vector3d.XAxis);
        using PolylineCurve shell = Square(plane, 5d);
        using PolylineCurve hole = Square(plane, 1d);
        PlanarRegion region = PlanarRegion.Validated(shell, [hole]).ThrowIfFail();
        (Circle circle, Seq<Point3d> touching) = await RhinoHost.RunAsync(new FittedCircle.Inscribed().Run(ModelGrid.Model, new PlanarSubject(plane) { Regions = [region] }));
        Point3d radiusPoint = Assert.Single(touching);
        double radius = 4d * Math.Sqrt(2d) / (1d + Math.Sqrt(2d));
        Assert.Equal(radius, circle.Radius, 2d * ModelGrid.Model.Absolute);
        Assert.Equal(5d - radius, Math.Abs((circle.Center - plane.Origin) * plane.XAxis), 2d * ModelGrid.Model.Absolute);
        Assert.Equal(5d - radius, Math.Abs((circle.Center - plane.Origin) * plane.YAxis), 2d * ModelGrid.Model.Absolute);
        Assert.Equal(radius, radiusPoint.DistanceTo(circle.Center), 2d * ModelGrid.Model.Absolute);
        Assert.True(shell.ClosestPoint(circle.Center, out double outer));
        Assert.True(hole.ClosestPoint(circle.Center, out double inner));
        Assert.Equal(radius, shell.PointAt(outer).DistanceTo(circle.Center), 2d * ModelGrid.Model.Absolute);
        Assert.Equal(radius, hole.PointAt(inner).DistanceTo(circle.Center), 2d * ModelGrid.Model.Absolute);
        Assert.Equal(0d, plane.DistanceTo(circle.Center), ModelGrid.Model.Absolute);
    }

    private static PolylineCurve Square(Plane plane, double halfSide)
        => new(new Rectangle3d(plane, new Interval(-halfSide, halfSide), new Interval(-halfSide, halfSide)).ToPolyline());
}
