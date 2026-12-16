using CsCheck;
using MathNet.Numerics;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CurvesTests {

    // --- [DOMAIN]

    [Fact]
    public void FiniteEndpointsCannotEncloseAnUnrepresentableParameterLength()
        => ParameterSpan.Validated(-double.MaxValue, double.MaxValue).RequireFailure().Single<GeometryError.Range<(double, double)>>();

    // --- [ROLLING]

    [Fact]
    public void AQuarterRadiusWheelTracesAnAstroidInsideTheFixedCircle()
        => Gen.Double[0.1, 10].Select(Gen.Double[0d, double.Tau]).Sample(static (radius, angle) => {
            AnalyticCurve roll = AnalyticCurve.Trochoid.Validated(new Roll.Inside(4, 1), radius, radius).ThrowIfFail();
            Vector3D<double> point = roll.At(angle);

            Assert.Equal(4 * radius * double.Pow(double.Cos(angle), 3), point.X, 1e-11);
            Assert.Equal(4 * radius * double.Pow(double.Sin(angle), 3), point.Y, 1e-11);
        });

    [Theory]
    [InlineData(3, 3)]
    [InlineData(6, 3)]
    public void AStationaryPointOrStraightDiameterCannotDefineARollingCurve(int teeth, int wheel)
        => AnalyticCurve.Trochoid.Validated(new Roll.Inside(teeth, wheel), 1, 1).RequireFailure().Single<GeometryError.Degenerate<Roll>>();

    [Fact]
    public void TheLastCuspMustFitAlongsideAllTheArchStarts()
        => AnalyticCurve.Trochoid.Validated(new Roll.Line(int.MaxValue), 1, 1).RequireFailure().Single<GeometryError.Cardinality<Roll>>();

    // --- [PERIODS]

    [Fact]
    public void AConstantAndASilentFrequencyDoNotLengthenTheFundamentalPeriod() {
        AnalyticCurve curve = AnalyticCurve.Harmonic.Validated([
            (0, new(3, 0, 0), default), (5, default, default), (6, default, new(0, 1, 0)), (9, new(1, 0, 0), default),
        ]).ThrowIfFail();

        Assert.Equal(double.Tau / 3, curve.Joins[^1], 1e-12);
    }

    [Fact]
    public void EqualAndOppositeHarmonicsCannotDescribeAMovingPoint()
        => AnalyticCurve.Harmonic.Validated([(2, new(1, 0, 0), default), (2, new(-1, 0, 0), default)])
            .RequireFailure().Single<GeometryError.Degenerate<Seq<(int, Vector3D<double>, Vector3D<double>)>>>();

    [Fact]
    public void APolarDiamondSplitsAtEachCornerAndReturnsToItsStartingAxis() {
        AnalyticCurve diamond = AnalyticCurve.Superformula.Validated((4, 1), (1, 1, 1), (2, 3)).ThrowIfFail();

        Assert.Equal([0d, double.Pi / 2, double.Pi, 3 * double.Pi / 2, double.Tau], diamond.Joins);
        Assert.All(diamond.Joins, turn => {
            Vector3D<double> point = diamond.At(turn);
            Assert.Equal(1d, double.Abs(point.X) / 2 + double.Abs(point.Y) / 3, 1e-12);
        });
    }

    // --- [CURVATURE]

    [Fact]
    public void AClothoidKeepsItsFresnelEndpointWhenTheSourcePolynomialIsReused() {
        Polynomial input = new(0d, 2d);
        AnalyticCurve.Intrinsic clothoid = AnalyticCurve.Intrinsic.Validated(input, ParameterSpan.Validated(0.5d, 1d).ThrowIfFail()).ThrowIfFail();
        input.Coefficients[1] = 999d;
        const double X = 1d - 1d / 10d + 1d / 216d - 1d / 9360d + 1d / 685440d - 1d / 76204800d;
        const double Y = 1d / 3d - 1d / 42d + 1d / 1320d - 1d / 75600d + 1d / 6894720d;

        Expect.Close(new Vector3D<double>(X, Y, 0), clothoid.At(1d), 1e-8, static (a, b) => (a - b).Length());
    }
}
