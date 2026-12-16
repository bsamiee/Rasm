using System.Globalization;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlacementTests {

    // --- [LAWS]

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

    // --- [STATIONS]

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
            Assert.InRange(pair.First.Frame.Origin.DistanceTo(axisOrigin + new Vector3d(7d * cos, 7d * sin, 4d)), 0d, ModelGrid.Model.Absolute);
            Assert.InRange((pair.First.Frame.XAxis - new Vector3d(cos, sin, 0)).Length, 0d, RhinoMath.SqrtEpsilon);
            Assert.InRange((pair.First.Frame.YAxis - new Vector3d(-sin, cos, 0)).Length, 0d, RhinoMath.SqrtEpsilon);
        });
        Assert.Equal(new[] { 0d, 1d / 3d, 2d / 3d, 1d }, stations.Map(static station => station.Normalized));
    }

    [Fact]
    public void SinglePolarStationRetainsTheStartFrame() {
        Plane start = new(new Point3d(3, 4, 5), Vector3d.YAxis, Vector3d.ZAxis);
        Station station = Assert.Single(new FrameArray.Polar(start, new Line(Point3d.Origin, new Point3d(0, 0, 1)), 1, Math.Tau).Stations(ModelGrid.Model).ThrowIfFail());
        Assert.Equal(new Station(0d, 0d, start), station);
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

    [Fact]
    public void LinearStationsTranslateWithoutRotatingAndNormalizeTheirIndices() {
        Plane start = new(new Point3d(7, -4, 5), Vector3d.ZAxis, Vector3d.XAxis);
        Vector3d step = new(-2, 5, 3);
        Seq<Station> stations = new FrameArray.Linear(start, step, 5).Stations(ModelGrid.Model).ThrowIfFail();
        Assert.Equal(5, stations.Count);
        Assert.All(stations.Select(static (station, index) => (station, index)), pair => {
            Assert.Equal(pair.index, pair.station.Parameter);
            Assert.Equal(pair.index * 0.25, pair.station.Normalized);
            Assert.Equal(start with { Origin = start.Origin + step * pair.index }, pair.station.Frame);
        });
    }

    [Fact]
    public void ParameterSpacingSortsAndDeduplicatesWithArcLengthNormalizedStations() {
        using LineCurve rail = new(new Point3d(3, -8, 7), new Point3d(23, -8, 7)) { Domain = new Interval(7, 17) };
        Seq<Station> stations = new FrameArray.Along(new Rail(rail), new Spacing.Parameters([17d, 9d, 7d, 9d, 14d])).Stations(ModelGrid.Model).ThrowIfFail();
        Assert.Equal(Seq(7d, 9d, 14d, 17d), stations.Map(static station => station.Parameter));
        Assert.All(
            stations.AsEnumerable().Zip(Seq(new Point3d(3, -8, 7), new Point3d(7, -8, 7), new Point3d(17, -8, 7), new Point3d(23, -8, 7))),
            static pair => Assert.InRange(pair.First.Frame.Origin.DistanceTo(pair.Second), 0d, ModelGrid.Model.Absolute));
        Assert.All(stations.AsEnumerable().Zip(Seq(0d, 0.2, 0.7, 1d)), static pair => Assert.Equal(pair.Second, pair.First.Normalized, RhinoMath.SqrtEpsilon));
        Assert.All(stations, static station => Assert.InRange((station.Frame.ZAxis - Vector3d.XAxis).Length, 0d, RhinoMath.SqrtEpsilon));
    }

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
        => ModelGrid.Turn.Select(ModelGrid.Offset, Gen.Int[0, 4], Gen.Int[1, 3]).Sample(static (turn, offset, rise, waves) => {
            Transform place = Transform.Translation(offset) * Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin);
            using Curve path = Curve.CreateInterpolatedCurve(Enumerable.Range(0, 25).Select(step => {
                (double sin, double cos) = double.SinCos(step % 24 * Math.Tau / 24d);
                return place * new Point3d(20d * cos, 12d * sin, rise * Math.Sin(waves * (step % 24) * Math.Tau / 24d));
            }), 3, CurveKnotStyle.ChordPeriodic);
            Seq<Plane> frames = new FrameArray.Along(new Rail(path), new Spacing.Count(96)).Stations(ModelGrid.Model).ThrowIfFail().Map(static station => station.Frame).Strict();
            double[] twists = [.. frames.Zip(frames.Tail.Add(frames[0]), static (from, to) => {
                Vector3d carried = Transform.Rotation(from.ZAxis, to.ZAxis, Point3d.Origin) * from.XAxis;
                return Math.Atan2(to.ZAxis * Vector3d.CrossProduct(carried, to.XAxis), carried * to.XAxis);
            })];
            Assert.InRange(Math.Abs(twists.Sum()), 0d, rise is 0 ? ModelGrid.Model.Angle : Math.PI);
            Assert.All(twists, static twist => Assert.InRange(Math.Abs(twist), 0d, 2d * Math.PI / 96d));
        });

    [Fact]
    public void PlacementAppliesTwistAndScaleInBasisThenOffsetInTargetFrame() {
        Plane basis = new(new Point3d(1, 2, 3), Vector3d.YAxis, Vector3d.ZAxis);
        Plane target = new(new Point3d(10, -4, 6), Vector3d.ZAxis, Vector3d.XAxis);
        LawPlacement placement = new() {
            Twist = new Law.Linear(0d, Math.Tau),
            Scale = new Law.Linear(1d, 5d),
            OffsetX = new Law.Linear(1d, 9d),
            OffsetY = new Law.Linear(-1d, -5d),
        };
        Transform map = placement.At(basis, target, 0.25);
        Assert.InRange((map * basis.PointAt(2, 5, 7)).DistanceTo(target.PointAt(-7, 2, 7)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange((map * basis.Origin).DistanceTo(target.PointAt(3, -2)), 0d, ModelGrid.Model.Absolute);
    }
}
