using System.Globalization;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

public sealed class PlacementTests {
    [Theory]
    [InlineData(1d)]
    [InlineData(-1d)]
    public void ThroughLawInterpolatesUnsortedKeysWithoutOvershootOrReversal(double sign) {
        Seq<(double At, double Value)> keys = [(0.85, sign * 41d), (0d, 0d), (1d, sign * 60d), (0.08, sign * 40d)];
        Law law = Law.Through.Validated(keys).ThrowIfFail();
        Assert.All(keys, key => Assert.Equal(key.Value, law.At(key.At), RhinoMath.SqrtEpsilon));
        Assert.All(keys.OrderBy(static key => key.At).Zip(keys.OrderBy(static key => key.At).Skip(1)), pair => {
            double[] values = [.. Enumerable.Range(0, 101).Select(step => sign * law.At(double.Lerp(pair.First.At, pair.Second.At, step / 100d)))];
            Assert.All(values, value => Assert.InRange(value, sign * pair.First.Value - RhinoMath.SqrtEpsilon, sign * pair.Second.Value + RhinoMath.SqrtEpsilon));
            Assert.All(values.Zip(values.Skip(1)), static adjacent => Assert.True(
                adjacent.Second >= adjacent.First - RhinoMath.SqrtEpsilon,
                string.Create(CultureInfo.InvariantCulture, $"non-monotone values {adjacent.First} and {adjacent.Second}")));
        });
    }

    [Fact]
    public void ThroughLawWithTwoKeysInterpolatesLinearlyBetweenThem()
        => ModelGrid.Fraction.Sample(static t => {
            Law law = Law.Through.Validated([(1d, 7d), (0d, -3d)]).ThrowIfFail();
            Assert.Equal(10d * t - 3d, law.At(t), RhinoMath.SqrtEpsilon);
        });

    [Fact]
    public void ThroughLawRequiresAtLeastTwoDistinctStations() {
        Assert.Equal(RhinoReason.OutOfRange, Law.Through.Validated([]).RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Equal(RhinoReason.OutOfRange, Law.Through.Validated([(0.25, 1d), (0.25, 2d)]).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    [Theory]
    [InlineData(double.NaN, 3d)]
    [InlineData(double.PositiveInfinity, 3d)]
    [InlineData(1d, double.NaN)]
    [InlineData(1d, double.NegativeInfinity)]
    public void ThroughLawRejectsNonFiniteKeyCoordinates(double at, double value)
        => Assert.Equal(RhinoReason.OutOfRange, Law.Through.Validated([(0d, 1d), (1d, 2d), (at, value)]).RequireFailure().Single<Fault<RhinoReason>>().Reason);

    [Theory]
    [InlineData(Math.Tau, 0.5 * Math.PI, 1.5 * Math.PI)]
    [InlineData(-Math.Tau, -0.5 * Math.PI, -1.5 * Math.PI)]
    [InlineData(Math.PI, Math.PI / 3d, Math.PI)]
    [InlineData(-Math.PI, -Math.PI / 3d, -Math.PI)]
    public void PolarStationsIncludePartialSweepEndButNeverDuplicateAFullTurn(double sweep, double second, double last) {
        Point3d axisOrigin = new(5, -2, 3);
        Plane start = Plane.WorldXY with { Origin = axisOrigin + new Vector3d(7, 0, 4) };
        Seq<Station> stations = new FrameArray.Polar(start, new Line(axisOrigin, axisOrigin + Vector3d.ZAxis), 4, sweep).Stations(ModelGrid.Model).ThrowIfFail();
        Assert.Equal(4, stations.Count);
        Assert.All(stations.AsEnumerable().Zip(Seq(0d, second, second * 2d, last)), pair => {
            (double sin, double cos) = double.SinCos(pair.Second);
            RhinoHost.PointsClose(axisOrigin + new Vector3d(7d * cos, 7d * sin, 4d), pair.First.Frame.Origin, ModelGrid.Model.Absolute);
            Assert.InRange((pair.First.Frame.XAxis - new Vector3d(cos, sin, 0)).Length, 0d, RhinoMath.SqrtEpsilon);
            Assert.InRange((pair.First.Frame.YAxis - new Vector3d(-sin, cos, 0)).Length, 0d, RhinoMath.SqrtEpsilon);
        });
        Assert.Equal(new[] { 0d, 1d / 3d, 2d / 3d, 1d }, stations.Map(static station => station.Normalized));
    }

    [Theory]
    [InlineData(0, Math.PI)]
    [InlineData(-1, Math.PI)]
    [InlineData(3, double.NaN)]
    [InlineData(3, double.PositiveInfinity)]
    public void PolarCountOrSweepOutsideItsDomainIsOutOfRange(int count, double sweep)
        => Assert.Equal(
            RhinoReason.OutOfRange,
            new FrameArray.Polar(Plane.WorldXY, new Line(Point3d.Origin, new Point3d(0, 0, 1)), count, sweep).Stations(ModelGrid.Model)
                .RequireFailure().Single<Fault<RhinoReason>>().Reason);

    [Theory]
    [InlineData(6.999)]
    [InlineData(17.001)]
    public void ParameterOutsideTheCurveDomainIsRejectedAtItsIndex(double outside) {
        using LineCurve rail = new(Point3d.Origin, new Point3d(20, 0, 0)) { Domain = new Interval(7, 17) };
        Fault<RhinoReason> fault = new FrameArray.Along(new Rail(rail), new Spacing.Parameters([7d, outside, 17d])).Stations(ModelGrid.Model)
            .RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
    }

    [Fact]
    public void EveryClosedRailClosesWithoutAnExtraTurn()
        => ModelGrid.Rigid.Select(Gen.Int[0, 4], Gen.Int[1, 3]).Sample(static (place, rise, waves) => {
            using Curve path = Curve.CreateInterpolatedCurve(Enumerable.Range(0, 25).Select(step => {
                (double sin, double cos) = double.SinCos(step % 24 * Math.Tau / 24d);
                return place * new Point3d(20d * cos, 12d * sin, rise * Math.Sin(waves * (step % 24) * Math.Tau / 24d));
            }), 3, CurveKnotStyle.ChordPeriodic);
            Seq<Plane> frames = new FrameArray.Along(new Rail(path), new Spacing.Count(96)).Stations(ModelGrid.Model).ThrowIfFail().Map(static station => station.Frame).Strict();
            Assert.Equal(96, frames.Count);
            double[] twists = [.. frames.Zip(frames.Tail.Add(frames[0]), static (from, to) => {
                Vector3d carried = Transform.Rotation(from.ZAxis, to.ZAxis, Point3d.Origin) * from.XAxis;
                return Math.Atan2(to.ZAxis * Vector3d.CrossProduct(carried, to.XAxis), carried * to.XAxis);
            })];
            Assert.InRange(Math.Abs(twists.Sum()), 0d, rise is 0 ? ModelGrid.Model.Angle : Math.PI);
            Assert.All(twists, static twist => Assert.InRange(Math.Abs(twist), 0d, 2d * Math.PI / 96d));
        });

    [Fact]
    public void UnsortedRepeatedStationsAreNormalizedByTravelInsideTheTrimmedRail()
        => Gen.Int[26, 74].Sample(static percent => {
            using NurbsCurve rail = NurbsCurve.Create(false, 2, [Point3d.Origin, new Point3d(2, 0, 0), new Point3d(12, 0, 0)]);
            rail.Domain = new Interval(0, 1);
            double t = percent / 100d;
            Spacing.Parameters sampling = new([0.75, t, 0.25, t]) { Within = Some(new Interval(0.25, 0.75)) };
            Seq<Station> stations = new FrameArray.Along(new Rail(rail), sampling).Stations(ModelGrid.Model).ThrowIfFail();
            Assert.Equal(Seq(0.25, t, 0.75), stations.Map(static station => station.Parameter));
            double distance = 4d * t + 8d * t * t;
            Assert.Equal((distance - 1.5) / 6d, stations[1].Normalized, RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(new Point3d(distance, 0, 0), stations[1].Frame.Origin, ModelGrid.Model.Absolute);
        });

    [Fact]
    public void PlacementTwistsAndScalesInTheBasisBeforeApplyingTheTargetOffset()
        => ModelGrid.Point.Select(ModelGrid.Fraction).Sample(static (local, t) => {
            Plane basis = new(new Point3d(1, 2, 3), Vector3d.YAxis, Vector3d.ZAxis);
            Plane target = new(new Point3d(10, -4, 6), Vector3d.ZAxis, Vector3d.XAxis);
            LawPlacement placement = new() {
                Twist = new Law.Linear(0d, double.Tau),
                Scale = new Law.Linear(1d, 5d),
                OffsetX = new Law.Linear(1d, 9d),
                OffsetY = new Law.Linear(-1d, -5d),
            };
            (double sin, double cos) = double.SinCos(double.Tau * t);
            double scale = 1d + 4d * t;
            Point3d expected = target.PointAt(1d + 8d * t + scale * (local.X * cos - local.Y * sin),
                -1d - 4d * t + scale * (local.X * sin + local.Y * cos), local.Z);
            Point3d placed = placement.At(basis, target, t) * basis.PointAt(local.X, local.Y, local.Z);
            RhinoHost.PointsClose(expected, placed, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task DisposingGridCopiesInFirstAxisOrderLeavesTheOriginalAlive() {
        using LineCurve original = new(Point3d.Origin, new Point3d(2, 0, 0));
        FrameArray.Grid grid = new(Plane.WorldXY, [(new Vector3d(0, 4, 0), 3), (new Vector3d(-3, 0, 7), 2)]);
        using (Shapes<GeometryBase> copies = await RhinoHost.RunAsync(new Arrayed(grid, Plane.WorldXY).Run(ModelGrid.Model, original))) {
            Assert.Equal(6, copies.Values.Count);
            Assert.All(copies.Values, (geometry, index) => {
                Curve copy = Assert.IsAssignableFrom<Curve>(geometry);
                Point3d start = new(-3 * (index / 3), 4 * (index % 3), 7 * (index / 3));
                RhinoHost.PointsClose(start, copy.PointAtStart, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(start + 2d * Vector3d.XAxis, copy.PointAtEnd, ModelGrid.Model.Absolute);
            });
        }
        Assert.Equal(2d, original.GetLength(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public void AZeroAxisCountReportsItsPositionBeforeExpandingTheGrid() {
        FrameArray.Grid grid = new(Plane.WorldXY, [(Vector3d.XAxis, 3), (Vector3d.YAxis, 0)]);
        Assert.Equal(Some(1), Expect.FailedReason(grid.Stations(ModelGrid.Model), RhinoReason.OutOfRange).Index);
    }

    [Fact]
    public void TrimmedLengthFractionsMeasureTravelRatherThanParameterSpacing() {
        using NurbsCurve rail = NurbsCurve.Create(false, 2, [Point3d.Origin, new(2, 0, 0), new(12, 0, 0)]);
        rail.Domain = new Interval(0, 1);
        Spacing.Lengths spacing = new([1d, 0.5d, 0d, 0.5d]) { Within = Some(new Interval(0.25, 0.75)) };
        Seq<double> parameters = spacing.On(ModelGrid.Model, rail).ThrowIfFail();
        Assert.Collection(parameters,
            start => Assert.Equal(1.5d, rail.PointAt(start).X, ModelGrid.Model.Absolute),
            middle => Assert.Equal(4.5d, rail.PointAt(middle).X, ModelGrid.Model.Absolute),
            end => Assert.Equal(7.5d, rail.PointAt(end).X, ModelGrid.Model.Absolute));
    }
}
