using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SpacingTests {

    // --- [CONTOURS]

    [Fact]
    public void AContourKeepsBothParametersAtASelfCrossing()
        => ModelGrid.Point.Select(ModelGrid.Size).Sample(static (crossing, width) => {
            Point3d first = crossing + new Vector3d(-width, -width, 0d);
            Point3d second = crossing + new Vector3d(width, width, 0d);
            Point3d third = crossing + new Vector3d(width, -width, 0d);
            Point3d fourth = crossing + new Vector3d(-width, width, 0d);
            using PolyCurve rail = new();
            Assert.True(rail.Append(new Line(first, second)));
            Assert.True(rail.Append(new Line(second, third)));
            Assert.True(rail.Append(new Line(third, fourth)));

            Spacing.Contour contour = new(crossing, crossing + width * 0.5d * Vector3d.XAxis, width);
            Seq<double> stations = contour.On(ModelGrid.Model, rail).ThrowIfFail();
            Assert.Collection(stations,
                at => Assert.Equal(rail.SegmentDomain(0).Mid, at, RhinoMath.SqrtEpsilon),
                at => Assert.Equal(rail.SegmentDomain(2).Mid, at, RhinoMath.SqrtEpsilon));
        }, iter: 32);

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AbsoluteToleranceDeterminesWhetherANearbyParallelRailOverlapsAContour(bool withinTolerance) {
        double separation = 4d * ModelGrid.Model.Absolute;
        using LineCurve rail = new(new Point3d(separation, -3d, 0d), new Point3d(separation, 5d, 0d)) { Domain = new Interval(7d, 13d) };
        Spacing.Contour contour = new(Point3d.Origin, new Point3d(separation / 2d, 0d, 0d), 8d * separation);
        Tolerances tolerances = Tolerances.Validated(withinTolerance ? 2d * separation : separation / 2d, ModelGrid.Model.Relative, ModelGrid.Model.Angle)
            .ThrowIfFail();

        double[] expected = withinTolerance ? [7d, 13d] : [];
        Assert.Equal(expected, contour.On(tolerances, rail).ThrowIfFail().AsEnumerable());
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AContourWithoutAValidAxisReportsItsEndpoints(bool unset) {
        using LineCurve rail = new(Point3d.Origin, new Point3d(7d, 0d, 0d));
        Spacing.Contour contour = new(Point3d.Origin, unset ? Point3d.Unset : Point3d.Origin, 1d);

        Assert.Equal(contour, Assert.IsType<Spacing.Contour>(Expect.FailedReason(contour.On(ModelGrid.Model, rail), RhinoReason.Invalid).Subject));
    }

    // --- [LENGTHS]

    [Fact]
    public void RepeatedLengthFractionsAreSortedAndMeasureTravelOnTheTrimmedRail()
        => Gen.Int[1, 99].Sample(static percent => {
            using NurbsCurve rail = NurbsCurve.Create(periodic: false, 2, [Point3d.Origin, new(2, 0, 0), new(12, 0, 0)]);
            Assert.NotNull(rail);
            rail.Domain = new Interval(0d, 1d);
            double fraction = percent / 100d;
            Spacing.Stations spacing = new(CurveMeasure.NormalizedLength, [1d, fraction, 0d, fraction]) { Within = Some(new Interval(0.25d, 0.75d)) };
            Seq<(double Parameter, double Coordinate)> stations = spacing.Coordinates(ModelGrid.Model, rail, CurveMeasure.NormalizedLength).ThrowIfFail();

            Assert.Equal(3, stations.Count);
            Assert.Equal(0.25d, stations[0].Parameter, RhinoMath.SqrtEpsilon);
            Assert.Equal(0.75d, stations[2].Parameter, RhinoMath.SqrtEpsilon);
            double t = stations[1].Parameter;
            Assert.Equal(1.5d + 6d * fraction, 4d * t + 8d * t * t, ModelGrid.Model.Absolute);
            Assert.Equal(fraction, stations[1].Coordinate, ModelGrid.Model.Absolute / 6d);
        }, iter: 32);

    [Fact]
    public void FittedStationsMeetTheEndOfTheSpanTheyStartFrom() {
        using PolylineCurve wall = new([Point3d.Origin, new(5, 0, 0), new(5, 13, 0)]);
        double corner = wall.Parameter(new Point3d(5, 0, 0)).ThrowIfFail();
        Spacing.Distance spacing = new(2.5d) { Fitted = true, Within = Some(new Interval(corner, wall.Domain.T1)) };
        Seq<(double Parameter, double Coordinate)> stations = spacing.Coordinates(ModelGrid.Model, wall, CurveMeasure.Length).ThrowIfFail();

        Assert.All(stations, (station, index) => Assert.Equal(2.6d * index, station.Coordinate, ModelGrid.Model.Absolute));
        RhinoHost.PointsClose(wall.PointAtEnd, wall.PointAt(stations[5].Parameter), ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(6.999d)]
    [InlineData(17.001d)]
    public void AnOutOfDomainParameterReportsItsPositionBeforeSorting(double outside) {
        using LineCurve rail = new(Point3d.Origin, new Point3d(20d, 0d, 0d)) { Domain = new Interval(7d, 17d) };
        Spacing.Stations spacing = new(CurveMeasure.Parameter, [17d, outside, 7d]);

        Assert.Equal(Some(1), Expect.FailedReason(spacing.On(ModelGrid.Model, rail), RhinoReason.OutOfRange).Index);
    }
}

public sealed class LawTests {
    [Fact]
    public void LocalTwistAndScaleLeaveTheTargetOffsetUntwisted()
        => ModelGrid.Point.Select(ModelGrid.Fraction).Sample(static (local, t) => {
            Plane basis = new(new Point3d(1, 2, 3), Vector3d.YAxis, Vector3d.ZAxis);
            Plane target = new(new Point3d(10, -4, 6), Vector3d.ZAxis, Vector3d.XAxis);
            LawPlacement placement = new() {
                Twist = (0d, double.Tau),
                Scale = (1d, 5d),
                OffsetX = (1d, 9d),
                OffsetY = (-1d, -5d),
            };
            (double sin, double cos) = double.SinCos(double.Tau * t);
            double scale = 1d + 4d * t;
            Point3d expected = target.PointAt(1d + 8d * t + scale * (local.X * cos - local.Y * sin),
                -1d - 4d * t + scale * (local.X * sin + local.Y * cos), local.Z);

            RhinoHost.PointsClose(expected, placement.At(basis, target, t) * basis.PointAt(local.X, local.Y, local.Z), ModelGrid.Model.Absolute);
        });
}
