using System.Globalization;
using CsCheck;
using Rasm.Geometry;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FramesAndMorphsTests {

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
            Assert.All(values.Zip(values.Skip(1)), static adjacent => Assert.True(adjacent.Second >= adjacent.First - RhinoMath.SqrtEpsilon, string.Create(CultureInfo.InvariantCulture, $"non-monotone values {adjacent.First} and {adjacent.Second}")));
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
        Seq<Station> stations = new Frames.Polar(start, new Line(axisOrigin, axisOrigin + Vector3d.ZAxis), 4, sweep).Stations(ModelGrid.Model).ThrowIfFail();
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
        Station station = Assert.Single(new Frames.Polar(start, new Line(Point3d.Origin, new Point3d(0, 0, 1)), 1, Math.Tau).Stations(ModelGrid.Model).ThrowIfFail());
        Assert.Equal(new Station(0d, 0d, start), station);
    }

    [Theory]
    [InlineData(0, Math.PI)]
    [InlineData(-1, Math.PI)]
    [InlineData(3, double.NaN)]
    [InlineData(3, double.PositiveInfinity)]
    public void PolarCountOrSweepOutsideItsDomainIsOutOfRange(int count, double sweep)
        => Assert.Equal(RhinoReason.OutOfRange, new Frames.Polar(Plane.WorldXY, new Line(Point3d.Origin, new Point3d(0, 0, 1)), count, sweep).Stations(ModelGrid.Model).RequireFailure().Single<Fault<RhinoReason>>().Reason);

    [Fact]
    public void LinearStationsTranslateWithoutRotatingAndNormalizeTheirIndices() {
        Plane start = new(new Point3d(7, -4, 5), Vector3d.ZAxis, Vector3d.XAxis);
        Vector3d step = new(-2, 5, 3);
        Seq<Station> stations = new Frames.Linear(start, step, 5).Stations(ModelGrid.Model).ThrowIfFail();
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
        Seq<Station> stations = new Frames.Along(new SweepRail(rail), new Spacing.Parameters([17d, 9d, 7d, 9d, 14d])).Stations(ModelGrid.Model).ThrowIfFail();
        Assert.Equal(Seq(7d, 9d, 14d, 17d), stations.Map(static station => station.Parameter));
        Assert.All(stations.AsEnumerable().Zip(Seq(new Point3d(3, -8, 7), new Point3d(7, -8, 7), new Point3d(17, -8, 7), new Point3d(23, -8, 7))), static pair => Assert.InRange(pair.First.Frame.Origin.DistanceTo(pair.Second), 0d, ModelGrid.Model.Absolute));
        Assert.All(stations.AsEnumerable().Zip(Seq(0d, 0.2, 0.7, 1d)), static pair => Assert.Equal(pair.Second, pair.First.Normalized, RhinoMath.SqrtEpsilon));
        Assert.All(stations, static station => Assert.InRange((station.Frame.ZAxis - Vector3d.XAxis).Length, 0d, RhinoMath.SqrtEpsilon));
    }

    [Theory]
    [InlineData(6.999)]
    [InlineData(17.001)]
    public void ParameterOutsideTheCurveDomainIsRejectedAtItsIndex(double outside) {
        using LineCurve rail = new(Point3d.Origin, new Point3d(20, 0, 0)) { Domain = new Interval(7, 17) };
        Fault<RhinoReason> fault = new Frames.Along(new SweepRail(rail), new Spacing.Parameters([7d, outside, 17d])).Stations(ModelGrid.Model).RequireFailure().Single<Fault<RhinoReason>>();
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
            Seq<Plane> frames = new Frames.Along(new SweepRail(path), new Spacing.Count(96)).Stations(ModelGrid.Model).ThrowIfFail().Map(static station => station.Frame).Strict();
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

    // --- [POINT_MORPHS]

    [Fact]
    public Task PointMorphSequenceComposesInOrderIncludingNestedAndEmptyParts()
        => ModelGrid.Point.Select(ModelGrid.Point).SampleAsync(static async (first, second) => {
            MorphKind kind = new MorphKind.Sequence([
                new MorphKind.Point(static p => new Point3d(p.X + 3d, p.Y - 7d, p.Z)),
                new MorphKind.Sequence([]),
                new MorphKind.Sequence([new MorphKind.Point(static p => new Point3d(2d * p.X, p.Y, -p.Z)), new MorphKind.Point(static p => new Point3d(p.X, p.Y + 2d, p.Z - 4d))]),
            ]);
            Seq<Point3d> result = await RhinoHost.RunAsync(Morphs.MorphPoint(ModelGrid.Model, [first, second], kind));
            Point3d[] expected = [new(2d * first.X + 6d, first.Y - 5d, -first.Z - 4d), new(2d * second.X + 6d, second.Y - 5d, -second.Z - 4d)];
            Assert.Equal(expected.Length, result.Count);
            Assert.All(result.AsEnumerable().Zip(expected), static pair => Assert.InRange(pair.First.DistanceTo(pair.Second), 0d, RhinoMath.SqrtEpsilon));
        });

    [Fact]
    public Task LatticeMorphMapsTheOrientedReferenceBoxThroughAnAffineControlNet()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction, ModelGrid.Fraction).SampleAsync(static async (u, v, w) => {
            Plane plane = new(new Point3d(4, -3, 7), Vector3d.ZAxis, Vector3d.XAxis);
            Box reference = new(plane, new Interval(-2, 6), new Interval(3, 7), new Interval(-5, 5));
            BezierVolume volume = BezierVolume.Validated(1, 1, 1, [new(11, -3, 5), new(18, -1, 4), new(9, 6, 9), new(16, 8, 8), new(14, -4, 17), new(21, -2, 16), new(12, 5, 21), new(19, 7, 20)]).ThrowIfFail();
            Point3d input = plane.PointAt(-2d + 8d * u, 3d + 4d * v, -5d + 10d * w);
            Point3d actual = Assert.Single(await RhinoHost.RunAsync(Morphs.MorphPoint(ModelGrid.Model, [input], new MorphKind.Lattice(reference, volume))));
            Point3d expected = new Point3d(11, -3, 5) + new Vector3d(7, 2, -1) * u + new Vector3d(-2, 9, 4) * v + new Vector3d(3, -1, 12) * w;
            Assert.InRange(actual.DistanceTo(expected), 0d, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task AlongMorphMapsRailPointsByArcLengthNotByNearestStation() {
        using LineCurve source = new(new Point3d(2, 3, 4), new Point3d(14, 3, 4)) { Domain = new Interval(7, 17) };
        using LineCurve target = new(new Point3d(9, -7, 2), new Point3d(9, -7, 32)) { Domain = new Interval(-4, 8) };
        MorphKind kind = new MorphKind.Along(new SweepRail(source), new SweepRail(target), new Spacing.Count(4));
        Seq<Point3d> actual = await RhinoHost.RunAsync(Morphs.MorphPoint(ModelGrid.Model, [new(2, 3, 4), new(5, 3, 4), new(11, 3, 4), new(14, 3, 4)], kind));
        Point3d[] expected = [new(9, -7, 2), new(9, -7, 9.5), new(9, -7, 24.5), new(9, -7, 32)];
        Assert.Equal(expected.Length, actual.Count);
        Assert.All(actual.AsEnumerable().Zip(expected), static pair => Assert.InRange(pair.First.DistanceTo(pair.Second), 0d, ModelGrid.Model.Absolute));
    }

    [Fact]
    public async Task AlongMorphCarriesAParallelLineWithoutJumpingWhereItsStationFramesTurn() {
        using LineCurve source = new(Point3d.Origin, new Point3d(60d, 0d, 0d));
        using Curve target = Curve.CreateInterpolatedCurve(Enumerable.Range(0, 33)
            .Select(static i => new Point3d(10d * double.CosPi(i / 8d), 10d * double.SinPi(i / 8d), i / 2d)), degree: 3);
        MorphKind kind = new MorphKind.Along(new SweepRail(source), new SweepRail(target) { Alignment = new Alignment.Roadlike(Vector3d.ZAxis) }, new Spacing.Count(9));
        Seq<Point3d> moved = await RhinoHost.RunAsync(Morphs.MorphPoint(ModelGrid.Model, toSeq(Enumerable.Range(0, 601)).Map(static step => new Point3d(step / 10d, 2d, 1d)), kind));
        double[] steps = [.. moved.Zip(moved.Tail, static (from, to) => from.DistanceTo(to))];
        Assert.InRange(steps.Max(), 0d, 2d * steps.Average());
    }

    // --- [NATIVE_MORPHS]

    [Fact]
    public async Task GeometryMorphPreservesTheSourceAndMapsEveryCurveSampleUnderARigidMove() {
        using NurbsCurve original = NurbsCurve.Create(periodic: false, 3, [new(1, 2, 3), new(4, 7, 2), new(8, 2, -1), new(12, -4, 6)]);
        Point3d[] before = [.. Enumerable.Range(0, 11).Select(step => original.PointAt(original.Domain.ParameterAt(step / 10d)))];
        using NurbsCurve morphed = Assert.Single(await RhinoHost.RunAsync(Morphs.Morph(ModelGrid.Model, [original],
            new MorphKind.Point(static p => new Point3d(5d - p.Y, 3d + p.X, p.Z - 7d)), preserveStructure: true, quickPreview: false)));
        Assert.NotSame(original, morphed);
        Assert.True(morphed.IsValidWithLog(out string log), log);
        Assert.Equal((original.Degree, original.Points.Count), (morphed.Degree, morphed.Points.Count));
        Assert.All(before.Select(static (point, index) => (point, index)), pair => {
            Point3d expected = new(5d - pair.point.Y, 3d + pair.point.X, pair.point.Z - 7d);
            Assert.InRange(original.PointAt(original.Domain.ParameterAt(pair.index / 10d)).DistanceTo(pair.point), 0d, RhinoMath.SqrtEpsilon);
            Assert.InRange(morphed.PointAt(morphed.Domain.ParameterAt(pair.index / 10d)).DistanceTo(expected), 0d, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task PlaneMorphRotatesItsAxesAndMovesItsOriginTogether() {
        Plane original = new(new Point3d(2, 3, 4), Vector3d.ZAxis, Vector3d.XAxis);
        Plane result = Assert.Single(await RhinoHost.RunAsync(Morphs.Morph(ModelGrid.Model, [original],
            new MorphKind.Point(static p => new Point3d(5d - p.Y, 3d + p.X, p.Z - 7d)), quickPreview: false)));
        Assert.InRange(result.Origin.DistanceTo(new Point3d(2, 5, -3)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange((result.XAxis - Vector3d.ZAxis).Length, 0d, RhinoMath.SqrtEpsilon);
        Assert.InRange((result.YAxis - Vector3d.YAxis).Length, 0d, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task ExceptionFromPointMapSurvivesNativeGeometryMorphAndLeavesSourceUnchanged() {
        using NurbsCurve original = NurbsCurve.Create(periodic: false, 3, [new(1, 2, 3), new(4, 7, 2), new(8, 2, -1), new(12, -4, 6)]);
        Point3d before = original.PointAtStart;
        Fin<Seq<NurbsCurve>> result = await RhinoHost.RunSafeAsync(Morphs.Morph(ModelGrid.Model, [original],
            new MorphKind.Point(static _ => throw new FormatException("invalid mapping")), preserveStructure: true, quickPreview: false));
        Error error = Assert.IsType<Fin<Seq<NurbsCurve>>.Fail>(result).Error;
        Assert.True(error.HasException<FormatException>(), error.ToString());
        Assert.Equal(before, original.PointAtStart);
    }

    [Fact]
    public async Task PlaneCallbackExceptionSurvivesNativeMorphAsItsOriginalErrorKind() {
        Fin<Seq<Plane>> result = await RhinoHost.RunSafeAsync(Morphs.Morph(ModelGrid.Model, [Plane.WorldXY],
            new MorphKind.Point(static _ => throw new FormatException("invalid mapping")), quickPreview: false));
        Error error = Assert.IsType<Fin<Seq<Plane>>.Fail>(result).Error;
        Assert.True(error.HasException<FormatException>(), error.ToString());
    }
}
