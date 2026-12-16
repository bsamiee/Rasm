using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Planar;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlanarAndFieldsTests {

    // --- [PLANAR_VALIDATION]

    [Fact]
    public async Task EmptyPlanarGeometryIsMissing()
        => Assert.Equal(
            RhinoReason.Missing,
            (await RhinoHost.RunSafeAsync(PlanarEnclosure.LeastArea(ModelGrid.Model, new PlanarSubject(Plane.WorldXY)))).RequireFailure().Single<Fault<RhinoReason>>().Reason);

    [Fact]
    public void OpenOuterBoundaryIsInvalid() {
        using LineCurve open = new(Point3d.Origin, new Point3d(5, 2, 0));
        Assert.Equal(RhinoReason.Invalid, PlanarRegion.Validated(open, []).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public void OpenHoleIsRejectedAtItsIndex() {
        using PolylineCurve shell = Square(Plane.WorldXY, 5d);
        using PolylineCurve closed = Square(Plane.WorldXY, 1d);
        using LineCurve open = new(new Point3d(2, 0, 0), new Point3d(3, 1, 0));
        Fault<RhinoReason> fault = PlanarRegion.Validated(shell, [closed, open]).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Invalid), Some(1)), (fault.Reason, fault.Index));
    }

    [Theory]
    [InlineData(-1d)]
    [InlineData(0d)]
    [InlineData(1d)]
    public async Task PointAtOrWithinPlaneToleranceProjectsToItsPlanarLocation(double multiple) {
        Point3d point = new(7, -3, multiple * ModelGrid.Model.Absolute);
        PlanarSubject input = new(Plane.WorldXY) { Points = [point] };
        PlanarEnclosure.Single single = Assert.IsType<PlanarEnclosure.Single>(await RhinoHost.RunAsync(PlanarEnclosure.LeastArea(ModelGrid.Model, input)));
        Assert.Equal(new Point3d(7, -3, 0), single.Location);
    }

    [Theory]
    [InlineData(-2d)]
    [InlineData(2d)]
    public async Task PointBeyondPlaneToleranceIsRejectedAtItsIndex(double multiple) {
        PlanarSubject input = new(Plane.WorldXY) { Points = [Point3d.Origin, new Point3d(7, -3, multiple * ModelGrid.Model.Absolute)] };
        Fault<RhinoReason> fault = (await RhinoHost.RunSafeAsync(PlanarEnclosure.LeastArea(ModelGrid.Model, input))).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
    }

    [Fact]
    public async Task InvalidPlaneIsRejectedBeforeAnalysis() {
        PlanarSubject input = new(default) { Points = [Point3d.Origin] };
        Assert.Equal(RhinoReason.Invalid, (await RhinoHost.RunSafeAsync(PlanarEnclosure.LeastArea(ModelGrid.Model, input))).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    // --- [ENCLOSURES]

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
    public Task EnclosingRectangleAndWidthPreserveAnObliqueRectanglesMeasures()
        => ModelGrid.Point.Select(ModelGrid.Turn, ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (origin, turn, length, shortSide) => {
            Transform rotation = Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin);
            Plane plane = new(origin, rotation * Vector3d.XAxis, rotation * Vector3d.YAxis);
            double longSide = length + shortSide;
            Point3d[] corners = [plane.PointAt(-3, 2), plane.PointAt(longSide - 3, 2), plane.PointAt(longSide - 3, shortSide + 2), plane.PointAt(-3, shortSide + 2)];
            PlanarSubject input = new(plane) { Points = [corners[2], corners[0], plane.PointAt(longSide / 2d - 3d, shortSide / 2d + 2d), corners[3], corners[1]] };
            Rectangle3d bounds = Assert.IsType<PlanarEnclosure.Rectangle>(await RhinoHost.RunAsync(PlanarEnclosure.LeastArea(ModelGrid.Model, input))).Bounds;
            (Line diameter, Line _, PlanarEnclosure _) = await RhinoHost.RunAsync(PlanarEnclosure.LeastWidth(ModelGrid.Model, input));
            Assert.Equal(longSide * shortSide, bounds.Area, 2d * (longSide + shortSide) * ModelGrid.Model.Absolute);
            Assert.Equal(shortSide, diameter.Length, ModelGrid.Model.Absolute);
            Assert.All(corners, corner => Assert.InRange(Enumerable.Range(0, 4).Min(index => corner.DistanceTo(bounds.Corner(index))), 0d, ModelGrid.Model.Absolute));
        });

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
        Assert.Equal(circle.Radius, radiusPoint.DistanceTo(circle.Center), ModelGrid.Model.Absolute);
        Assert.Equal(0d, plane.DistanceTo(circle.Center), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task EmptyCircleBetweenSquareCornerSitesHasHalfDiagonalRadius() {
        Plane plane = new(new Point3d(7, -5, 2), Vector3d.YAxis, Vector3d.ZAxis);
        using PolylineCurve boundary = Square(plane, 5d);
        PlanarRegion region = PlanarRegion.Validated(boundary, []).ThrowIfFail();
        Seq<Point3d> obstacles = [plane.PointAt(-5, -5), plane.PointAt(5, -5), plane.PointAt(5, 5), plane.PointAt(-5, 5)];
        (Circle circle, Seq<Point3d> touching) =
            await RhinoHost.RunAsync(new FittedCircle.Empty { Within = [region] }.Run(ModelGrid.Model, new PlanarSubject(plane) { Points = obstacles }));
        Point3d radiusPoint = Assert.Single(touching);
        Assert.InRange(circle.Center.DistanceTo(plane.Origin), 0d, ModelGrid.Model.Absolute);
        Assert.Equal(5d * Math.Sqrt(2d), circle.Radius, ModelGrid.Model.Absolute);
        Assert.InRange(obstacles.Min(point => point.DistanceTo(radiusPoint)), 0d, ModelGrid.Model.Absolute);
    }

    // --- [HULLS_AND_CELLS]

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

    [Theory]
    [InlineData(0d)]
    [InlineData(1d)]
    public async Task BothConcaveRatioEndpointsProduceTheConvexQuadrilateral(double ratio) {
        Seq<Point3d> points = [new(1, 1, 0), new(8, 1, 0), new(8, 5, 0), new(1, 5, 0)];
        using Shapes<Curve> boundary = await RhinoHost.RunAsync(new PlanarBoundary.Concave(new ConcaveCriterion.EdgeLengthRatio(ratio))
            .Run(ModelGrid.Model, new PlanarSubject(Plane.WorldXY) { Points = points }));
        Polyline hull = Assert.IsType<Polyline>(Assert.IsType<PolylineCurve>(Assert.Single(boundary.Values)).ToPolyline());
        Assert.True(hull.IsClosed);
        Assert.Equal(28d, Area(hull), ModelGrid.Model.Absolute);
        Assert.All(points, point => Assert.Contains(point, hull));
    }

    [Theory]
    [InlineData(6d, 4d)]
    [InlineData(10d, 6d)]
    public async Task VoronoiCellsAreClippedToTheFrameAndMeetAtTheSitesBisector(double rightSite, double bisector) {
        using Shapes<Curve> diagram = await RhinoHost.RunAsync(new PlanarBoundary.Cells(new Interval(0d, 10d), new Interval(0d, 6d))
            .Run(ModelGrid.Model, new PlanarSubject(Plane.WorldXY) { Points = [new(2, 3, 0), new(rightSite, 3, 0)] }));
        Seq<Polyline> cells = diagram.Values.Map(static cell => Assert.IsType<PolylineCurve>(cell).ToPolyline()).Strict();
        Assert.Equal(2, cells.Count);
        Polyline left = cells[0];
        Polyline right = cells[1];
        Assert.True(left.IsClosed && right.IsClosed);
        Assert.Equal(6d * bisector, Area(left), ModelGrid.Model.Absolute);
        Assert.Equal(6d * (10d - bisector), Area(right), ModelGrid.Model.Absolute);
        Assert.Equal(0d, left.Min(static p => p.X), ModelGrid.Model.Absolute);
        Assert.Equal(bisector, left.Max(static p => p.X), ModelGrid.Model.Absolute);
        Assert.Equal(bisector, right.Min(static p => p.X), ModelGrid.Model.Absolute);
        Assert.Equal(10d, right.Max(static p => p.X), ModelGrid.Model.Absolute);
        Assert.All(cells.Bind(static cell => toSeq(cell)), static point => {
            Assert.InRange(point.Y, 0d, 6d);
            Assert.Equal(0d, point.Z, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task SiteOutsideTheClippingFrameIsRejectedAtItsIndex() {
        Fault<RhinoReason> fault = (await RhinoHost.RunSafeAsync(new PlanarBoundary.Cells(new Interval(0d, 10d), new Interval(0d, 6d))
                .Run(ModelGrid.Model, new PlanarSubject(Plane.WorldXY) { Points = [new(2, 3, 0), new(10d + ModelGrid.Model.Absolute, 3, 0)] })))
            .RequireFailure()
            .Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
    }

    // --- [FIELD_DISTANCES]

    [Fact]
    public void SolidFieldUsesSignedDistancesInTheBoxsOwnPlane()
        => ModelGrid.Point.Select(ModelGrid.Turn).Sample(static (origin, turn) => {
            Transform rotation = Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin);
            Plane plane = new(origin, rotation * Vector3d.XAxis, rotation * Vector3d.YAxis);
            ScalarField field = GeometryFields.Solid(new Box(plane, new Interval(-2, 5), new Interval(1, 7), new Interval(-3, 2))).ThrowIfFail();
            Assert.Equal(-2d, field.Distance(plane.PointAt(0, 4, 0).ToVector3D()), ModelGrid.Model.Absolute);
            Assert.Equal(0d, field.Distance(plane.PointAt(5, 4, 0).ToVector3D()), ModelGrid.Model.Absolute);
            Assert.Equal(5d, field.Distance(plane.PointAt(8, 11, 0).ToVector3D()), ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task CurveDistanceUsesTheClosestPointIncludingPastTheEndpoint() {
        using LineCurve line = new(new Point3d(1, 3, 5), new Point3d(9, 3, 5));
        (double Before, double Past, double On) sampled = await RhinoHost.RunAsync(GeometryFields.Distance(line, static field =>
            IO.pure((field.Distance(new(4, 0, 1)), field.Distance(new(21, 0, 1)), field.Distance(new(7, 3, 5))))));
        Assert.Equal(5d, sampled.Before, ModelGrid.Model.Absolute);
        Assert.Equal(13d, sampled.Past, ModelGrid.Model.Absolute);
        Assert.Equal(0d, sampled.On, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task CappedExtrusionDistanceReleasesItsBrepWhenSamplingEnds() {
        using NurbsCurve circle = new Circle(Plane.WorldXY, 3d).ToNurbsCurve();
        using Extrusion? created = Extrusion.Create(circle, 5d, cap: true);
        Extrusion capped = Assert.IsType<Extrusion>(created);
        ScalarField escaped = await RhinoHost.RunAsync(GeometryFields.Distance(capped, static field => IO.pure(field)));
        Assert.Throws<ObjectDisposedException>(() => escaped.Distance(new(9, 0, 1)));
    }

    [Theory]
    [InlineData(7d, -2d)]
    [InlineData(9d, 0d)]
    [InlineData(12d, 3d)]
    public void SignedSolidFieldDistinguishesInteriorBoundaryAndExterior(double x, double expected) {
        using Brep? box = new Box(new BoundingBox(1, -4, -6, 9, 5, 8)).ToBrep();
        ScalarField field = GeometryFields.Signed(ModelGrid.Model, Interior.Solid.Validated(Assert.IsType<Brep>(box)).ThrowIfFail()).ThrowIfFail();
        Assert.Equal(expected, field.Distance(new(x, 0, 1)), ModelGrid.Model.Absolute);
    }

    // --- [ISOSURFACES]

    [Fact]
    public async Task SphereIsosurfaceIsClosedAndConvergesToTheAnalyticSphere() {
        Point3d center = new(3, -2, 5);
        const double Radius = 4d;
        const int Resolution = 32;
        ScalarField field = ScalarField.Ball.Validated(center.ToVector3D(), Radius).ThrowIfFail();
        using Mesh mesh = await RhinoHost.RunAsync(new ImplicitMesh(Resolution) { RootSteps = 5 }.Run(ModelGrid.Model, field).Bind(static made => made.Only));
        Assert.True(mesh.IsValidWithLog(out string log), log);
        Assert.True(mesh.IsClosed);
        Assert.NotEmpty(mesh.Vertices);
        const double Cell = 2d * Radius / Resolution;
        Assert.All(mesh.Vertices, point => Assert.Equal(Radius, center.DistanceTo(new Point3d(point)), Cell / 4d));
        using VolumeMassProperties? mass = VolumeMassProperties.Compute(mesh);
        Assert.InRange(
            Math.Abs(Assert.IsType<VolumeMassProperties>(mass).Volume), 4d / 3d * Math.PI * Math.Pow(Radius - Cell, 3d), 4d / 3d * Math.PI * Math.Pow(Radius + Cell, 3d));
    }

    [Fact]
    public async Task DegenerateMeshingBoxIsInvalid() {
        ScalarField field = ScalarField.Ball.Validated(new(0, 0, 0), 4d).ThrowIfFail();
        Assert.Equal(RhinoReason.Invalid, (await RhinoHost.RunSafeAsync(new ImplicitMesh(16) { Within = new BoundingBox(-6, -6, 0, 6, 6, 0) }
            .Run(ModelGrid.Model, field))).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    [Theory]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.NegativeInfinity)]
    public async Task AnyNonFiniteSampleInvalidatesTheIsosurface(double nonFinite) {
        ScalarField field = new ScalarField.Measured(point => point.X > 5d ? nonFinite : Math.Sqrt(point.X * point.X + point.Y * point.Y + point.Z * point.Z) - 4d, None);
        Assert.Equal(RhinoReason.Invalid, (await RhinoHost.RunSafeAsync(new ImplicitMesh(16) { Within = new BoundingBox(-6, -6, -6, 6, 6, 6) }
            .Run(ModelGrid.Model, field))).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    // --- [GEOMETRY]

    private static PolylineCurve Square(Plane plane, double halfSide)
        => new([
            plane.PointAt(-halfSide, -halfSide),
            plane.PointAt(halfSide, -halfSide),
            plane.PointAt(halfSide, halfSide),
            plane.PointAt(-halfSide, halfSide),
            plane.PointAt(-halfSide, -halfSide),
        ]);

    private static double Area(Polyline polygon)
        => Math.Abs(Enumerable.Range(1, polygon.Count - 1).Sum(index => polygon[index - 1].X * polygon[index].Y - polygon[index].X * polygon[index - 1].Y)) / 2d;
}
