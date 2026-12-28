using Rasm.Geometry.Curves;
using Rasm.Geometry.Splines;
using CsCheck;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests.Splines;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SplineTests {

    // --- [TANGENTS]

    [Fact]
    public void EndpointTangentsReproduceACubicAtEveryInteriorParameter() {
        (Vector3D<double> start, Vector3D<double> outgoing, Vector3D<double> incoming, Vector3D<double> end) = Assert.Single(HermiteSpline.Through([
            (default, new(17, 8, 9), new(1, 0, 0)),
            (new(1, 1, 1), new(1, 2, 3), new(4, 5, 6)),
        ]).ThrowIfFail().Spans);

        Gen.Double[0d, 1d].Sample(t => {
            double s = 1d - t;
            Vector3D<double> point = s * s * s * start + 3 * s * t * (s * outgoing + t * incoming) + t * t * t * end;

            Expect.Close(new Vector3D<double>(t, t * t, t * t * t), point, 1e-12, static (a, b) => (a - b).Length());
        });
    }

    [Fact]
    public void TheClosingCatmullRomSpanMeetsTheFirstOnTheBisectingTangent() {
        HermiteSpline loop = HermiteSpline.KochanekBartels([default, new(6, 0, 0), new(0, 12, 0), default], 0, 0, 0).ThrowIfFail();
        Vector3D<double> tangent = new(3, -6, 0);

        Assert.Equal(tangent, 3d * (loop.Spans[^1].End - loop.Spans[^1].EndControl));
        Assert.Equal(tangent, 3d * (loop.Spans[0].StartControl - loop.Spans[0].Start));
    }

    [Fact]
    public void TensionContinuityAndBiasWeighTheChordsOnEachSideByTheKochanekBartelsFactors() {
        HermiteSpline spline = HermiteSpline.KochanekBartels([default, new(12, 0, 0), new(12, 24, 0)], 0.5, 0.5, 0.5).ThrowIfFail();

        Assert.Equal(new Vector3D<double>(2.25, 4.5, 0), 3d * (spline.Spans[0].End - spline.Spans[0].EndControl));
        Assert.Equal(new Vector3D<double>(6.75, 1.5, 0), 3d * (spline.Spans[1].StartControl - spline.Spans[1].Start));
    }

    // --- [CONICS]

    [Theory]
    [InlineData(0d)]
    [InlineData(1d)]
    [InlineData(double.NaN)]
    public void TheConicMidpointMustLieStrictlyBetweenChordAndApex(double rho) => ConicRho.Validated(rho).RequireFailure().Single<GeometryReason.Range<double>>();

    [Fact]
    public void TheMidpointOfASymmetricConicReachesTheRequestedFractionOfItsAltitude()
        => Gen.Double[0.01, 0.99].Sample(static fraction => {
            RationalQuadratic arc = RationalQuadratic.Rho(new(-2, 0, 0), new(0, 7, 0), new(2, 0, 0), ConicRho.Validated(fraction).ThrowIfFail()).ThrowIfFail();
            Vector3D<double> midpoint = (arc.Start + 2 * arc.Weight * arc.Apex + arc.End) / (2 + 2 * arc.Weight);

            Assert.Equal(7 * fraction, midpoint.Y, 1e-12);
        });

    [Fact]
    public void AnUnequalAngleConicStaysOnTheRightBranchOfItsHyperbola() {
        RationalQuadratic arc = RationalQuadratic.Hyperbola(3, 2, ParameterSpan.Validated(-0.5, 1.75).ThrowIfFail()).ThrowIfFail();

        Gen.Double[0d, 1d].Sample(t => {
            double s = 1d - t;
            double weight = 2 * t * s * arc.Weight;
            Vector3D<double> point = (s * s * arc.Start + weight * arc.Apex + t * t * arc.End) / (s * s + weight + t * t);

            Assert.Equal(1d, point.X * point.X / 9 - point.Y * point.Y / 4, 1e-11);
            Assert.True(point.X > 0);
        });
    }

    [Fact]
    public void AFiniteAngleCannotAuthorizeAnInfiniteControlPoint()
        => RationalQuadratic.Hyperbola(double.MaxValue, 1d, ParameterSpan.Validated(0d, 2d).ThrowIfFail())
            .RequireFailure().Single<GeometryReason.Range<(double, double, ParameterSpan)>>();

    // --- [PATCHES]

    [Fact]
    public void TheBernsteinNetReproducesAQuadraticByLinearPatchAfterItsInputMatrixChanges()
        => Gen.Int[-10, 10].Array[6].Select(Gen.Double[0d, 1d], Gen.Double[0d, 1d]).Sample(static (terms, s, t) => {
            Matrix<double> power = Matrix<double>.Build.Dense(3, 2, (row, column) => terms[2 * row + column]);
            Matrix<double> zero = Matrix<double>.Build.Dense(3, 2);
            HomogeneousGrid grid = HomogeneousGrid.Validated(zero, power, zero, zero).ThrowIfFail();
            power.Clear();
            Matrix<double> net = grid.Bernstein(ParameterSpan.Validated(-2, 1).ThrowIfFail(), ParameterSpan.Validated(1, 5).ThrowIfFail())[1];
            double u = 3 * s - 2;
            double v = 1 + 4 * t;
            double expected = terms[0] + terms[1] * v + u * (terms[2] + terms[3] * v + u * (terms[4] + terms[5] * v));
            Vector<double> rows = net * Vector<double>.Build.DenseOfArray([1 - t, t]);

            Assert.Equal(expected, rows.DotProduct(Vector<double>.Build.DenseOfArray([(1 - s) * (1 - s), 2 * s * (1 - s), s * s])), 1e-10);
        });

    [Fact]
    public void AnEvenPowerHasAlternatingControlSignsAcrossTheOriginBeyondBinomialOverflow() {
        const int Degree = 1100;
        Matrix<double> power = Matrix<double>.Build.Dense(Degree + 1, 2, static (row, column) => (row, column) is (Degree, 1) ? 1d : 0d);
        HomogeneousGrid grid = HomogeneousGrid.Validated(power, power, power, power).ThrowIfFail();
        HomogeneousGrid net = grid.Bernstein(ParameterSpan.Validated(-1d, 1d).ThrowIfFail(), ParameterSpan.Validated(-2d, 3d).ThrowIfFail());
        Matrix<double> x = net[0];

        Assert.All(Enumerable.Range(0, Degree + 1), row => {
            double sign = int.IsEvenInteger(row) ? 1d : -1d;
            Assert.Equal(-2d * sign, x[row, 0], 1e-12);
            Assert.Equal(3d * sign, x[row, 1], 1e-12);
        });
    }

    // --- [CAGES]

    [Fact]
    public void AControlCountThatWrapsToZeroCannotDescribeAnEmptyCage()
        => BezierVolume.Validated(int.MaxValue, int.MaxValue, int.MaxValue, []).RequireFailure().Single<GeometryReason.Cardinality<int>>();

    [Fact]
    public void ALinearControlRampSurvivesDegreesWhoseCentralBinomialsOverflow() {
        const int Degree = 1100;
        Seq<Vector3D<double>> controls = toSeq(
            from plane in Enumerable.Range(0, 4)
            from index in Enumerable.Range(0, Degree + 1)
            select new Vector3D<double>(index / (double)Degree, plane, 1));
        BezierVolume volume = BezierVolume.Validated(Degree, 1, 1, controls).ThrowIfFail();

        Vector3D<double>[] parameters = [new(0.5, 0.25, 0.75), new(0.75, 0.25, 0.75)];
        Span<Vector3D<double>> points = stackalloc Vector3D<double>[parameters.Length];
        volume.AtMany(parameters, points).ThrowIfFail();

        Assert.Equal(parameters[0].X, points[0].X, 1e-10);
        Assert.Equal(parameters[1].X, points[1].X, 1e-10);
    }

    [Fact]
    public void AQuadraticByCubicCageReproducesMixedPowersEvenOutsideTheUnitCube() {
        Seq<Vector3D<double>> controls = toSeq(
            from w in Enumerable.Range(0, 4)
            from v in Enumerable.Range(0, 3)
            from u in Enumerable.Range(0, 2)
            select new Vector3D<double>(u, v is 2 ? u : 0, w is 3 ? v / 2d : 0));
        BezierVolume cage = BezierVolume.Validated(1, 2, 3, controls).ThrowIfFail();

        Gen.Double[-0.5, 1.5].Array[3].Sample(values => {
            (double u, double v, double w) = (values[0], values[1], values[2]);

            Expect.Close(new Vector3D<double>(u, u * v * v, v * w * w * w), cage.At(new(u, v, w)), 1e-10, static (a, b) => (a - b).Length());
        });
    }
}
