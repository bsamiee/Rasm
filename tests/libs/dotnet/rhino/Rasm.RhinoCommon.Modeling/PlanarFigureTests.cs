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
        Fault<RhinoReason> fault = Expect.FailedReason(PlanarRegion.Validated(hole ? boundary : open, hole ? [closedHole, open] : []), RhinoReason.Invalid);
        Assert.Equal(hole ? nameof(PlanarRegion.Holes) : nameof(PlanarRegion.Boundary), fault.Subject);
        Assert.Equal(hole ? Some(1) : Option<int>.None, fault.Index);
    }

    [Theory]
    [InlineData(-1d)]
    [InlineData(1d)]
    public async Task APointIsTakenOntoThePlaneFromTheToleranceAndNamedFromBeyondIt(double side) {
        double offset = side * double.BitIncrement(ModelGrid.Model.Absolute);
        PlanarFigure held = new(Plane.WorldYZ) { Points = [new(side * ModelGrid.Model.Absolute, 7, -3)] };
        PlanarFigure beyond = new(Plane.WorldYZ) { Points = [Point3d.Origin, new(offset, 7, -3)] };
        Assert.Equal(new Point3d(0, 7, -3), Assert.IsType<Point3d>((await RhinoHost.RunAsync(held.EnclosingRectangle(ModelGrid.Model))).Value));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(beyond.EnclosingRectangle(ModelGrid.Model), RhinoReason.OutOfRange);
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
        PlanarFigure input = new(plane) { Points = [plane.PointAt(0, 4), plane.PointAt(9, 4), plane.PointAt(-2, 4), plane.PointAt(3, 4)] };
        Line line = Assert.IsType<Line>((await RhinoHost.RunAsync(input.EnclosingRectangle(ModelGrid.Model))).Value);
        Assert.Equal([new Point3d(5, -9, 7), new Point3d(5, 2, 7)], new[] { line.From, line.To }.Order());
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
        double radius = 4d * Math.Sqrt(2d) / (1d + Math.Sqrt(2d));
        Vector3d offset = circle.Center - plane.Origin;
        Assert.Equal(radius, circle.Radius, 2d * ModelGrid.Model.Absolute);
        Assert.Equal(5d - radius, Math.Abs(offset * plane.XAxis), 2d * ModelGrid.Model.Absolute);
        Assert.Equal(5d - radius, Math.Abs(offset * plane.YAxis), 2d * ModelGrid.Model.Absolute);
        Assert.Equal(0d, plane.DistanceTo(circle.Center), ModelGrid.Model.Absolute);
        Assert.Equal(radius, Assert.Single(touching).DistanceTo(circle.Center), 2d * ModelGrid.Model.Absolute);
    }

    // --- [CELLS]

    [Fact]
    public async Task ARepeatedSiteAndOneOutsideTheFrameAreNamedBeforeTheirCellIsLost() {
        PlanarBoundary.Cells cells = new(new Interval(0, 10), new Interval(0, 6));
        PlanarFigure repeated = new(Plane.WorldXY) { Points = [new(2, 3, 0), new(7, 1, 0), new(2, 3, 0)] };
        PlanarFigure outside = new(Plane.WorldXY) { Points = [new(2, 3, 0), new(10d + ModelGrid.Model.Absolute, 3, 0)] };
        Assert.Equal(Some(2), (await Expect.FailReasonAsync(cells.Run(ModelGrid.Model, repeated), RhinoReason.Repeated)).Index);
        Fault<RhinoReason> fault = (await cells.Run(ModelGrid.Model, outside).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
        Assert.Equal(outside.Points[1], fault.Subject);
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
    public Task ClippedVoronoiAreasFollowTheBisectorEvenWhenSitesArriveRightToLeft()
        => Gen.Int[1, 4].Select(Gen.Int[6, 10], Gen.Bool).SampleAsync(static async (left, right, reversed) => {
            Point3d west = new(left, 3, 0);
            Point3d east = new(right, 3, 0);
            PlanarFigure sites = new(Plane.WorldXY) { Points = reversed ? [east, west] : [west, east] };
            using Shapes<Curve> diagram = await RhinoHost.RunAsync(new PlanarBoundary.Cells(new Interval(0, 10), new Interval(0, 6)).Run(ModelGrid.Model, sites));
            Seq<(double Area, Point3d Center)> cells = await RhinoHost.RunAsync(
                Modeling.Analysis.MassProperties.Area.Measure(ModelGrid.Model, diagram.Geometry, static cell => (cell.Area, cell.Centroid)));
            Assert.Equal(sites.Points.Count, cells.Count);
            double middle = (left + right) / 2d;
            Assert.All(cells, (cell, index) => {
                Interval span = sites.Points[index] == west ? new Interval(0, middle) : new Interval(middle, 10);
                Assert.Equal(6d * span.Length, cell.Area, 2d * (6d + span.Length) * ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(span.Mid, 3, 0), cell.Center, ModelGrid.Model.Absolute);
            });
        });

    // --- [CONCAVE_BOUNDARIES]

    [Theory]
    [InlineData(0d, 14d)]
    [InlineData(1d, 24d)]
    public async Task TheRatioEndpointsEitherIndentTheHypotenuseOrKeepTheWholeTriangle(double ratio, double area) {
        PlanarFigure scan = new(Plane.WorldXY) { Points = [Point3d.Origin, new(8, 0, 0), new(0, 6, 0), new(2, 2, 0)] };
        using Shapes<Curve> hull = await RhinoHost.RunAsync(new PlanarBoundary.Concave(ConcaveCriterion.EdgeLengthRatio, ratio).Run(ModelGrid.Model, scan));
        Assert.Equal(area, Assert.Single(await RhinoHost.RunAsync(
            Modeling.Analysis.MassProperties.Area.Measure(ModelGrid.Model, hull.Geometry, static region => region.Area))), ModelGrid.Model.Absolute);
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
        Assert.Equal(ratio, fault.Subject);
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
            Seq<Line> cuts = Seq(2.5d, 0.25d, joint).Map(angle => new Line(insideRail.PointAt(angle), outsideRail.PointAt(angle)));
            using Shapes<Curve> stones = await RhinoHost.RunAsync(new RailOutlines(cuts).Run(ModelGrid.Model, (inner, outer)));
            double sector = 0.5d * (outside * outside - (double)radius * radius);
            Assert.Equal(Seq(Seq(1, 2), Seq(2, 0)), stones.Sources);
            Assert.All(stones.Values, stone => {
                Point3d shared = cuts[2].PointAt(0.5d);
                Assert.True(stone.IsClosed);
                Assert.True(stone.ClosestPoint(shared, out double at));
                RhinoHost.PointsClose(shared, stone.PointAt(at), ModelGrid.Model.Absolute);
            });
            Assert.Collection(await RhinoHost.RunAsync(Modeling.Analysis.MassProperties.Area.Measure(ModelGrid.Model, stones.Geometry, static stone => stone.Area)),
                first => Assert.Equal(sector * (joint - 0.25d), first, ModelGrid.Model.Absolute),
                second => Assert.Equal(sector * (2.5d - joint), second, ModelGrid.Model.Absolute));
        }, iter: 12);

    [Fact]
    public async Task AMissedOuterRailIdentifiesTheCutThatWouldLeaveTheLastOutlineOpen() {
        using LineCurve inner = new(Point3d.Origin, new Point3d(10, 0, 0));
        using LineCurve outer = new(new Point3d(0, 3, 0), new Point3d(8, 3, 0));
        Seq<Line> cuts = Seq(1d, 4d, 9d).Map(static x => new Line(new Point3d(x, 0, 0), new Point3d(x, 3, 0)));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new RailOutlines(cuts).Run(ModelGrid.Model, (inner, outer)), RhinoReason.Missing);
        Assert.Equal(cuts[2], fault.Subject);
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
        Seq<(double Area, Point3d Center)> measured = await RhinoHost.RunAsync(
            Modeling.Analysis.MassProperties.Area.Measure(ModelGrid.Model, pieces.Geometry, static piece => (piece.Area, piece.Centroid)));
        Assert.Equal(2, measured.Count);
        Assert.All(measured, static (piece, index) => {
            Assert.Equal(index is 0 ? 9d : 6d, piece.Area, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(index is 0 ? 7.5 : 2d, 1.5, 0), piece.Center, ModelGrid.Model.Absolute);
        });
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AnExplicitSpanOnClosedRailsRunsFromItsFirstCutAcrossTheSeamToItsSecond(bool opposite) {
        Circle insideRail = new(Plane.WorldXY, 4d);
        Circle outsideRail = new(Plane.WorldXY, 7d);
        using ArcCurve inner = new(insideRail);
        using ArcCurve outer = new(opposite ? new Circle(new Plane(Point3d.Origin, Vector3d.YAxis, Vector3d.XAxis), outsideRail.Radius) : outsideRail);
        Seq<Line> cuts = Seq(1d, 3d, 5d).Map(angle => new Line(insideRail.PointAt(angle), outsideRail.PointAt(angle)));
        RailOutlines outlines = new(cuts) { Spans = Some(Seq((0, 1), (2, 0))) };
        using Shapes<Curve> pieces = await RhinoHost.RunAsync(outlines.Run(ModelGrid.Model, (inner, outer)));
        Seq<double> areas = await RhinoHost.RunAsync(Modeling.Analysis.MassProperties.Area.Measure(ModelGrid.Model, pieces.Geometry, static piece => piece.Area));
        Circle between = new(Plane.WorldXY, 5.5d);
        Assert.Equal(Seq(Seq(0, 1), Seq(2, 0)), pieces.Sources);
        Assert.All(pieces.Values.Zip(areas), (piece, index) => {
            Assert.Equal(16.5d * (index is 0 ? 2d : double.Tau - 4d), piece.Second, ModelGrid.Model.Absolute);
            Assert.Equal(PointContainment.Inside, piece.First.Contains(between.PointAt(index is 0 ? 2d : 0d), Plane.WorldXY, ModelGrid.Model.Absolute));
        });
    }
}
