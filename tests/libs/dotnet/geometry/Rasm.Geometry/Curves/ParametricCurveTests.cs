using CsCheck;
using MathNet.Numerics;
using Rasm.Geometry.Curves;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ParametricCurveTests {
    private static void Close(Vector3D<double> expected, Vector3D<double> actual, double tolerance) => Expect.Close(expected, actual, tolerance, static (a, b) => (a - b).Length());

    // --- [DOMAINS]

    [Fact]
    public void FiniteEndpointsCannotEncloseAnUnrepresentableParameterLength()
        => Expect.FailedReason(ParameterSpan.Validated(-double.MaxValue, double.MaxValue), GeometryReason.OutOfRange);

    [Fact]
    public void AConstantAndASilentFrequencyDoNotLengthenTheFundamentalPeriod() {
        ParametricCurve curve = ParametricCurve.Harmonic.Validated([
            (0, new(3, 0, 0), default), (5, default, default), (6, default, new(0, 1, 0)), (9, new(1, 0, 0), default),
        ]).ThrowIfFail();

        Assert.Equal(double.Tau / 3, curve.Domain.End, 1e-12);
    }

    [Fact]
    public void EqualAndOppositeHarmonicsCannotDescribeAMovingPoint()
        => Expect.FailedReason(ParametricCurve.Harmonic.Validated([(2, new(1, 0, 0), default), (2, new(-1, 0, 0), default)]), GeometryReason.Degenerate);

    [Fact]
    public void TheSpansOfAPolarDiamondMeetAtItsAxisVerticesInOrder()
        => Gen.Double[0.5d, 10d].Select(Gen.Double[0.5d, 10d]).Sample(static (width, height) => {
            ParametricCurve diamond = ParametricCurve.Superformula.Validated((4, 1), (1, 1, 1), (width, height)).ThrowIfFail();
            Vector3D<double>[] vertices = [new(width, 0d, 0d), new(0d, height, 0d), new(-width, 0d, 0d), new(0d, -height, 0d), new(width, 0d, 0d)];

            Assert.Equal(vertices.Length, diamond.Joins.Count);
            Assert.All(diamond.Joins.Zip(toSeq(vertices)), pair => Close(pair.Second, diamond.At(pair.First), 1e-12));
        });

    // --- [TRACES]

    [Fact]
    public void AQuarterRadiusWheelTracesAnAstroidInsideTheFixedCircle()
        => Gen.Double[0.1, 10].Select(Gen.Double[0d, double.Tau]).Sample(static (radius, angle) => {
            Vector3D<double> point = ParametricCurve.Harmonic.Hypotrochoid((4, 1), radius, radius).ThrowIfFail().At(angle);

            Assert.Equal(4 * radius * double.Pow(double.Cos(angle), 3), point.X, 1e-11);
            Assert.Equal(4 * radius * double.Pow(double.Sin(angle), 3), point.Y, 1e-11);
        });

    [Fact]
    public void EveryJoinOfAnEpicycloidIsOneOfItsCuspsOnTheFixedCircle()
        => Gen.Int[1, 12].Select(Gen.Int[1, 12]).Sample(static (teeth, wheel) => {
            ParametricCurve epicycloid = ParametricCurve.Harmonic.Epitrochoid((teeth, wheel), 1d, 1d).ThrowIfFail();

            Assert.Equal(teeth / (int)Euclid.GreatestCommonDivisor(teeth, wheel) + 1, epicycloid.Joins.Count);
            Assert.All(epicycloid.Joins, join => Assert.Equal((double)teeth / wheel, epicycloid.At(join).Length(), 1e-9));
        });

    [Theory]
    [InlineData(3, 3)]
    [InlineData(6, 3)]
    public void AStationaryPointOrStraightDiameterCannotDefineARollingCurve(int teeth, int wheel)
        => Expect.FailedReason(ParametricCurve.Harmonic.Hypotrochoid((teeth, wheel), 1, 1), GeometryReason.Degenerate);

    [Fact]
    public void TheLastCuspMustFitAlongsideAllTheArchStarts() => Expect.FailedReason(ParametricCurve.Harmonic.Cycloid(int.MaxValue, 1, 1), GeometryReason.Count);

    [Fact]
    public void AFiniteRollingRadiusCannotAuthorizeAnInfiniteOrbit()
        => Expect.FailedReason(ParametricCurve.Harmonic.Epitrochoid((1, 1), double.MaxValue, 0d), GeometryReason.OutOfRange);

    [Fact]
    public void AClothoidKeepsItsFresnelEndpointWhenTheSourcePolynomialIsReused() {
        Polynomial input = new(0d, 2d);
        ParametricCurve.Intrinsic clothoid = ParametricCurve.Intrinsic.Validated(input, ParameterSpan.Validated(0.5d, 1d).ThrowIfFail()).ThrowIfFail();
        input.Coefficients[1] = 999d;
        const double X = 1d - 1d / 10d + 1d / 216d - 1d / 9360d + 1d / 685440d - 1d / 76204800d;
        const double Y = 1d / 3d - 1d / 42d + 1d / 1320d - 1d / 75600d + 1d / 6894720d;

        Close(new(X, Y, 0), clothoid.At(1d), 1e-8);
    }

    [Fact]
    public void ArcLengthStationsKeepRequestOrderAcrossPiecesWithDifferentSpeeds() {
        ParametricCurve ramp = new ParametricCurve.Function(static t => new(3d * t, 4d * t, DDScalar1<double>.Zero), ParameterSpan.Validated(1d, 2d).ThrowIfFail());
        ParametricCurve rise = new ParametricCurve.Function(static t => new(6d * DDScalar1<double>.One, 8d * DDScalar1<double>.One, t * t - 4d), ParameterSpan.Validated(2d, 4d).ThrowIfFail());
        ParametricCurve path = ParametricCurve.Joined.Validated([ramp, rise], 1e-10d).ThrowIfFail();

        Seq<CurvePoint> stations = path.AtLengths([10d, 5d, 0d, 2.5d, 17d, 10d]).ThrowIfFail();

        Assert.Equal(17d, path.Length(), 1e-10d);
        Assert.Equal(6, stations.Count);
        Assert.Equal(2d, stations[0].Parameter, 1e-10d);
        Close(new(6, 8, 5), stations[0].Position, 1e-10d);
        Close(new(6, 8, 0), stations[1].Position, 1e-10d);
        Close(new(3, 4, 0), stations[2].Position, 1e-10d);
        Close(new(4.5, 6, 0), stations[3].Position, 1e-10d);
        Close(new(6, 8, 12), stations[4].Position, 1e-10d);
        Assert.Equal(stations[0], stations[5]);
    }

    [Fact]
    public void AProjectedCrossingCountsOnlyWhereBothCurvesReachTheSameHeight() {
        ParametricCurve arch = new ParametricCurve.Function(static t => new(t, t * t, t), ParameterSpan.Validated(-2d, 2d).ThrowIfFail());
        ParametricCurve rail = new ParametricCurve.Function(static t => new(4d - t, DDScalar1<double>.One, DDScalar1<double>.One), ParameterSpan.Validated(2d, 6d).ThrowIfFail());

        (CurvePoint first, CurvePoint second) = Assert.Single(arch.Crossings(rail, 1e-4d).ThrowIfFail());

        Assert.Equal(1d, first.Parameter, 1e-10d);
        Assert.Equal(3d, second.Parameter, 1e-10d);
        Close(new(1, 1, 1), first.Position, 1e-10d);
        Close(first.Position, second.Position, 1e-10d);
    }

    [Fact]
    public void NearlyParallelRailsWithTheSamePlanMeetAtTheirChangeOfGrade() {
        ParametricCurve level = new ParametricCurve.Function(static t => new(t, t, DDScalar1<double>.Zero), ParameterSpan.Validated(0, 8).ThrowIfFail());
        ParametricCurve slope = new ParametricCurve.Function(static t => new(2d * t, 2d * t, 1e-9d * (t - 1d)), ParameterSpan.Validated(0, 4).ThrowIfFail());

        (CurvePoint first, CurvePoint second) = Assert.Single(level.Crossings(slope, 1e-12d).ThrowIfFail());

        Assert.Equal(2d, first.Parameter, 1e-10d);
        Assert.Equal(1d, second.Parameter, 1e-10d);
        Close(new(2, 2, 0), first.Position, 1e-10d);
        Close(first.Position, second.Position, 1e-12d);
    }

    // --- [OFFSETS]

    [Fact]
    public void AnOffsetFormulaAcceleratesByTheThirdDerivativeOfTheCurveItFollows()
        => Gen.Double[0.1d, 1.9d].Select(Gen.Double[-0.5d, 0.5d]).Sample(static (at, distance) => {
            ParametricCurve chain = new ParametricCurve.Function(
                static t => new(t, DDScalar1<double>.Cosh(t), DDScalar1<double>.Zero), ParameterSpan.Validated(0d, 2d).ThrowIfFail());
            (double sech, double tanh) = (1d / double.Cosh(at), double.Tanh(at));

            Close(new(2d * distance * sech * sech * tanh, double.Cosh(at) + distance * sech * (tanh * tanh - sech * sech), 0d),
                ParametricCurve.Offset.Validated(chain, distance).ThrowIfFail().Evaluate(at).Acceleration, 1e-8);
        });
}
