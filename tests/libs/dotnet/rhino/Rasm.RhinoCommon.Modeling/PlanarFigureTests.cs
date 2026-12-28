using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlanarFigureTests {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void AnOpenRingIdentifiesWhetherTheBoundaryOrAHoleNeedsToBeClosed(bool hole) {
        using PolylineCurve boundary = new(new Rectangle3d(Plane.WorldXY, new Interval(0, 6), new Interval(0, 5)).ToPolyline());
        using PolylineCurve closedHole = new(new Rectangle3d(Plane.WorldXY, new Interval(1, 2), new Interval(1, 2)).ToPolyline());
        using LineCurve open = new(new Point3d(3, 1, 0), new Point3d(4, 2, 0));
        Fault<RhinoReason> fault = Expect.FailedReason(
            PlanarRegion.Validated(hole ? boundary : open, hole ? [closedHole, open] : []), RhinoReason.Invalid);
        Assert.Equal(hole ? nameof(PlanarRegion.Holes) : nameof(PlanarRegion.Boundary), fault.Subject);
        Assert.Equal(hole ? Some(1) : Option<int>.None, fault.Index);
    }

    [Theory]
    [InlineData(-1d)]
    [InlineData(-0.5d)]
    [InlineData(0.5d)]
    [InlineData(1d)]
    public async Task APointWithinThePlaneToleranceProjectsOntoThePlane(double factor) {
        PlanarFigure input = new(Plane.WorldYZ) { Points = [new(factor * ModelGrid.Model.Absolute, 7, -3)] };
        PlanarEnclosure enclosure = await RhinoHost.RunAsync(input.EnclosingRectangle(ModelGrid.Model));
        Assert.Equal(new Point3d(0, 7, -3), Assert.IsType<Point3d>(enclosure.Value));
    }

    [Theory]
    [InlineData(-1d)]
    [InlineData(1d)]
    public async Task APointBeyondThePlaneToleranceIdentifiesItsInput(double sign) {
        double offset = sign * double.BitIncrement(ModelGrid.Model.Absolute);
        PlanarFigure input = new(Plane.WorldYZ) { Points = [Point3d.Origin, new(offset, 7, -3)] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(input.EnclosingRectangle(ModelGrid.Model), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(offset, fault.Subject);
    }

    // --- [FITTED_SHAPES]

    [Fact]
    public Task AnObliqueRectangleKeepsItsAreaAndWidthInTheRequestedPlane()
        => ModelGrid.Frame.Select(ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (plane, length, shortSide) => {
            double longSide = length + shortSide;
            Point3d[] corners = [plane.PointAt(-3, 2), plane.PointAt(longSide - 3, 2), plane.PointAt(longSide - 3, shortSide + 2), plane.PointAt(-3, shortSide + 2)];
            PlanarFigure input = new(plane) { Points = [corners[2], corners[0], plane.PointAt(longSide / 2d - 3d, shortSide / 2d + 2d), corners[3], corners[1]] };
            (Line diameter, Line _, PlanarEnclosure enclosure) = await RhinoHost.RunAsync(input.LeastWidth(ModelGrid.Model));
            Rectangle3d bounds = Assert.IsType<Rectangle3d>(enclosure.Value);
            Assert.Equal(longSide * shortSide, bounds.Area, 2d * (longSide + shortSide) * ModelGrid.Model.Absolute);
            Assert.Equal(shortSide, diameter.Length, ModelGrid.Model.Absolute);
            Assert.All(corners, corner => RhinoHost.PointsClose(corner, Enumerable.Range(0, 4).Select(bounds.Corner).MinBy(corner.DistanceTo), ModelGrid.Model.Absolute));
        });

    [Fact]
    public async Task CollinearPointsEncloseOnlyTheirExtremeSegment() {
        Plane plane = new(new Point3d(5, -7, 3), Vector3d.YAxis, Vector3d.ZAxis);
        Point3d start = plane.PointAt(-2, 4);
        Point3d end = plane.PointAt(9, 4);
        PlanarFigure input = new(plane) { Points = [plane.PointAt(0, 4), end, start, plane.PointAt(3, 4)] };
        Line line = Assert.IsType<Line>((await RhinoHost.RunAsync(input.EnclosingRectangle(ModelGrid.Model))).Value);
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
            PlanarFigure scan = new(plane) { Points = [plane.PointAt(width / 4d, height / 3d), east, origin, north] };
            Triangle3d triangle = Assert.IsType<Triangle3d>((await RhinoHost.RunAsync(scan.EnclosingTriangle(ModelGrid.Model))).Value);
            Assert.Equal((double)width * height / 2d, triangle.Area, 2d * (width + height) * ModelGrid.Model.Absolute);
            Assert.All(Seq(origin, east, north), point => Assert.Contains(Seq(triangle.A, triangle.B, triangle.C),
                vertex => vertex.DistanceTo(point) <= ModelGrid.Model.Absolute));
        });

    [Fact]
    public async Task InscribedCircleAvoidsTheHoleAndTouchesBothBoundaries() {
        Plane plane = new(new Point3d(12, -7, 4), Vector3d.ZAxis, Vector3d.XAxis);
        PolylineCurve Square(double halfSide) => new(new Rectangle3d(plane, new Interval(-halfSide, halfSide), new Interval(-halfSide, halfSide)).ToPolyline());
        using PolylineCurve shell = Square(5d);
        using PolylineCurve hole = Square(1d);
        PlanarRegion region = PlanarRegion.Validated(shell, [hole]).ThrowIfFail();
        (Circle circle, Seq<Point3d> touching) = await RhinoHost.RunAsync(new PlanarFigure(plane) { Regions = [region] }.InscribedCircle(ModelGrid.Model));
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

    // --- [CELLS]

    [Fact]
    public async Task CoincidentSitesReportTheRepeatedInputBeforeClippingCanDropItsCell() {
        PlanarFigure sites = new(Plane.WorldXY) { Points = [new(2, 3, 0), new(7, 1, 0), new(2, 3, 0)] };
        PlanarBoundary.Cells cells = new(new Interval(0, 10), new Interval(0, 6));
        Fault<RhinoReason> repeated = await Expect.FailReasonAsync(cells.Run(ModelGrid.Model, sites), RhinoReason.Repeated);
        Assert.Equal(Some(2), repeated.Index);
    }

    [Fact]
    public async Task InvalidClippingCoordinatesAreRejectedAsFrameBounds() {
        Interval width = new(RhinoMath.UnsetValue, 10d);
        Interval height = new(0d, 6d);
        PlanarFigure sites = new(Plane.WorldXY) { Points = [new(2, 3, 0), new(8, 3, 0)] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new PlanarBoundary.Cells(width, height).Run(ModelGrid.Model, sites), RhinoReason.Invalid);
        Assert.Equal((width, height), Assert.IsType<(Interval, Interval)>(fault.Subject));
    }

    [Fact]
    public async Task SiteOutsideTheClippingFrameIsRejectedAtItsIndex() {
        PlanarFigure sites = new(Plane.WorldXY) { Points = [new(2, 3, 0), new(10d + ModelGrid.Model.Absolute, 3, 0)] };
        PlanarBoundary.Cells cells = new(new Interval(0, 10), new Interval(0, 6));
        Fault<RhinoReason> fault = (await cells.Run(ModelGrid.Model, sites).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
        Assert.Equal(sites.Points[1], fault.Subject);
    }

    [Fact]
    public Task ClippedVoronoiAreasFollowTheBisectorEvenWhenSitesArriveRightToLeft()
        => Gen.Int[1, 4].Select(Gen.Int[6, 10], Gen.Bool).SampleAsync(static async (left, right, reversed) => {
            Point3d west = new(left, 3, 0);
            Point3d east = new(right, 3, 0);
            PlanarFigure sites = new(Plane.WorldXY) { Points = reversed ? [east, west] : [west, east] };
            using Shapes<Curve> diagram = await RhinoHost.RunAsync(new PlanarBoundary.Cells(new Interval(0, 10), new Interval(0, 6)).Run(ModelGrid.Model, sites));
            Assert.Equal(sites.Points.Count, diagram.Values.Count);
            double middle = (left + right) / 2d;
            Assert.All(diagram.Values, (cell, index) => {
                using AreaMassProperties? mass = AreaMassProperties.Compute(cell);
                Assert.NotNull(mass);
                Interval span = sites.Points[index] == west ? new Interval(0, middle) : new Interval(middle, 10);
                Assert.Equal(6d * span.Length, mass.Area, 2d * (6d + span.Length) * ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(span.Mid, 3, 0), mass.Centroid, ModelGrid.Model.Absolute);
            });
        });

    // --- [CONCAVE_BOUNDARIES]

    [Theory]
    [InlineData(0d, 14d)]
    [InlineData(1d, 24d)]
    public async Task TheRatioEndpointsEitherIndentTheHypotenuseOrKeepTheWholeTriangle(double ratio, double area) {
        PlanarFigure scan = new(Plane.WorldXY) { Points = [Point3d.Origin, new(8, 0, 0), new(0, 6, 0), new(2, 2, 0)] };
        PlanarBoundary.Concave boundary = new(ConcaveCriterion.EdgeLengthRatio, ratio);
        using Shapes<Curve> hull = await RhinoHost.RunAsync(boundary.Run(ModelGrid.Model, scan));
        using AreaMassProperties? region = AreaMassProperties.Compute(Assert.Single(hull.Values));
        Assert.NotNull(region);
        Assert.Equal(area, region.Area, ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(-double.Epsilon)]
    [InlineData(1.0000000000000002)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task ConcaveRatioOutsideUnitIntervalIsOutOfRange(double ratio) {
        PlanarFigure scan = new(Plane.WorldXY) { Points = [new(1, 1, 0), new(8, 1, 0), new(8, 5, 0), new(1, 5, 0)] };
        PlanarBoundary.Concave boundary = new(ConcaveCriterion.EdgeLengthRatio, ratio);
        Fault<RhinoReason> fault = (await boundary.Run(ModelGrid.Model, scan).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal(Some(RhinoReason.OutOfRange), fault.Reason);
        Assert.Equal(ratio, Assert.IsType<double>(fault.Subject));
    }
}

public sealed class RailOutlinesTests {
    [Fact]
    public Task AdjacentRailOutlinesKeepTheSharedCutAndEncloseTheirOwnAnnularSectors()
        => Gen.Int[3, 20].Select(Gen.Int[1, 8], ModelGrid.Fraction).SampleAsync(static async (radius, width, fraction) => {
            double outside = radius + width;
            Circle insideRail = new(Plane.WorldXY, radius);
            Circle outsideRail = new(Plane.WorldXY, outside);
            using ArcCurve inner = new(insideRail);
            using ArcCurve outer = new(outsideRail);
            double joint = 0.75d + fraction;
            Line start = new(insideRail.PointAt(0.25d), outsideRail.PointAt(0.25d));
            Line middle = new(insideRail.PointAt(joint), outsideRail.PointAt(joint));
            Line end = new(insideRail.PointAt(2.5d), outsideRail.PointAt(2.5d));
            using Shapes<Curve> stones = await RhinoHost.RunAsync(new RailOutlines(Seq(end, start, middle)).Run(ModelGrid.Model, (inner, outer)));
            Assert.Equal(2, stones.Values.Count);
            Assert.All(stones.Values, (stone, index) => {
                Assert.True(stone.IsClosed);
                Assert.True(stone.ClosestPoint(middle.PointAt(0.5d), out double at));
                RhinoHost.PointsClose(middle.PointAt(0.5d), stone.PointAt(at), ModelGrid.Model.Absolute);
                double sweep = index is 0 ? joint - 0.25d : 2.5d - joint;
                using AreaMassProperties? mass = AreaMassProperties.Compute(stone);
                Assert.NotNull(mass);
                Assert.Equal(0.5d * (outside * outside - (double)radius * radius) * sweep, mass.Area, ModelGrid.Model.Absolute);
            });
            Assert.Equal(Seq(Seq(1, 2), Seq(2, 0)), stones.Sources);
        }, iter: 12);

    [Fact]
    public async Task AMissedOuterRailIdentifiesTheCutThatWouldLeaveTheLastOutlineOpen() {
        using LineCurve inner = new(Point3d.Origin, new Point3d(10d, 0d, 0d));
        using LineCurve outer = new(new Point3d(0d, 3d, 0d), new Point3d(8d, 3d, 0d));
        Line first = new(new Point3d(1d, 0d, 0d), new Point3d(1d, 3d, 0d));
        Line middle = new(new Point3d(4d, 0d, 0d), new Point3d(4d, 3d, 0d));
        Line last = new(new Point3d(9d, 0d, 0d), new Point3d(9d, 3d, 0d));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(
            new RailOutlines(Seq(first, middle, last)).Run(ModelGrid.Model, (inner, outer)), RhinoReason.Missing);
        Assert.Equal(last, Assert.IsType<Line>(fault.Subject));
        Assert.Equal(Some(2), fault.Index);
    }

    [Fact]
    public async Task ExplicitSpansCanSkipAndReverseCutsWithoutRenumberingThem() {
        using LineCurve inner = new(Point3d.Origin, new Point3d(10, 0, 0));
        using LineCurve outer = new(new Point3d(10, 3, 0), new Point3d(0, 3, 0));
        Seq<Line> cuts = Seq(1d, 3d, 6d, 9d).Map(static x => new Line(new Point3d(x, 0, 0), new Point3d(x, 3, 0)));
        RailOutlines outlines = new(cuts) { Spans = Some(Seq((3, 2), (0, 1))) };
        using Shapes<Curve> pieces = await RhinoHost.RunAsync(outlines.Run(ModelGrid.Model, (inner, outer)));
        Assert.Equal(Seq(Seq(3, 2), Seq(0, 1)), pieces.Sources);
        Assert.Equal(2, pieces.Values.Count);
        Assert.All(pieces.Values, static (piece, index) => {
            using AreaMassProperties? region = AreaMassProperties.Compute(piece);
            Assert.NotNull(region);
            Assert.Equal(index is 0 ? 9d : 6d, region.Area, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(index is 0 ? 7.5d : 2d, 1.5d, 0), region.Centroid, ModelGrid.Model.Absolute);
        });
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AnExplicitSpanOnClosedRailsRunsFromItsFirstCutAcrossTheSeamToItsSecond(bool opposite) {
        Circle insideRail = new(Plane.WorldXY, 4d);
        Circle outsideRail = new(Plane.WorldXY, 7d);
        Circle between = new(Plane.WorldXY, 5.5d);
        using ArcCurve inner = new(insideRail);
        using ArcCurve outer = new(opposite ? new Circle(new Plane(Point3d.Origin, Vector3d.YAxis, Vector3d.XAxis), outsideRail.Radius) : outsideRail);
        Seq<Line> cuts = Seq(1d, 3d, 5d).Map(angle => new Line(insideRail.PointAt(angle), outsideRail.PointAt(angle)));
        RailOutlines outlines = new(cuts) { Spans = Some(Seq((0, 1), (2, 0))) };
        using Shapes<Curve> pieces = await RhinoHost.RunAsync(outlines.Run(ModelGrid.Model, (inner, outer)));
        Assert.Equal(Seq(Seq(0, 1), Seq(2, 0)), pieces.Sources);
        Assert.Equal(2, pieces.Values.Count);
        Assert.All(pieces.Values, (piece, index) => {
            double sweep = index is 0 ? 2d : double.Tau - 4d;
            using AreaMassProperties? region = AreaMassProperties.Compute(piece);
            Assert.NotNull(region);
            Assert.Equal(0.5d * (49d - 16d) * sweep, region.Area, ModelGrid.Model.Absolute);
            Assert.Equal(PointContainment.Inside, piece.Contains(between.PointAt(index is 0 ? 2d : 0d), Plane.WorldXY, ModelGrid.Model.Absolute));
        });
    }
}
