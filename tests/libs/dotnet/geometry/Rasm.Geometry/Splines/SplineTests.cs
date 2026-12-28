using System.Runtime.Intrinsics;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Splines;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests.Splines;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SplineTests {
    private static void Close(Vector3D<double> expected, Vector3D<double> actual, double tolerance) => Expect.Close(expected, actual, tolerance, static (a, b) => (a - b).Length());

    // --- [TANGENTS]

    [Fact]
    public void EndpointTangentsReproduceACubicAtEveryInteriorParameter() {
        ParametricCurve cubic = ParametricCurve.Spline.Hermite([
            (default, new(17, 8, 9), new(1, 0, 0)),
            (new(1, 1, 1), new(1, 2, 3), new(4, 5, 6)),
        ]).ThrowIfFail();

        Gen.Double[0d, 1d].Sample(t => Close(new(t, t * t, t * t * t), cubic.At(t), 1e-12));
    }

    [Fact]
    public void TheClosingCatmullRomSpanMeetsTheFirstOnTheBisectingTangent() {
        ParametricCurve loop = ParametricCurve.Spline.KochanekBartels([default, new(6, 0, 0), new(0, 12, 0), default], 0, 0, 0).ThrowIfFail();

        Close(new(3, -6, 0), loop.Evaluate(0d).Velocity, 1e-12);
        Close(new(3, -6, 0), loop.Evaluate(3d).Velocity, 1e-12);
    }

    [Fact]
    public void TensionContinuityAndBiasWeighTheChordsOnEachSideByTheKochanekBartelsFactors() {
        ParametricCurve spline = ParametricCurve.Spline.KochanekBartels([default, new(12, 0, 0), new(12, 24, 0)], 0.5, 0.5, 0.5).ThrowIfFail();

        Close(new(2.25, 4.5, 0), spline.Evaluate(double.BitDecrement(1d)).Velocity, 1e-12);
        Close(new(6.75, 1.5, 0), spline.Evaluate(1d).Velocity, 1e-12);
    }

    [Fact]
    public void AnInterpolatingSplineKeepsItsAccelerationAcrossEveryPoint() {
        Seq<Vector3D<double>> points = [default, new(3, 1, 0), new(4, 4, 2), new(1, 5, 3), new(-2, 2, 1)];
        ParametricCurve spline = ParametricCurve.Spline.Interpolating(points).ThrowIfFail();

        Assert.All(points.Zip(spline.Joins), pair => Close(pair.First, spline.At(pair.Second), 1e-12));
        Assert.All(spline.Joins.Tail.Init, join => Close(spline.Evaluate(double.BitDecrement(join)).Acceleration, spline.Evaluate(join).Acceleration, 1e-9));
    }

    // --- [CONICS]

    [Theory]
    [InlineData(0d)]
    [InlineData(1d)]
    [InlineData(double.NaN)]
    public void TheConicMidpointMustLieStrictlyBetweenChordAndApex(double rho)
        => Expect.FailedReason(ParametricCurve.Spline.Conic(default, new(1, 1, 0), new(2, 0, 0), rho), GeometryReason.OutOfRange);

    [Fact]
    public void TheMidpointOfASymmetricConicReachesTheRequestedFractionOfItsAltitude()
        => Gen.Double[0.01, 0.99].Sample(static fraction =>
            Assert.Equal(7 * fraction, ParametricCurve.Spline.Conic(new(-2, 0, 0), new(0, 7, 0), new(2, 0, 0), fraction).ThrowIfFail().At(0.5d).Y, 1e-12));

    [Fact]
    public void AnUnequalAngleConicStaysOnTheRightBranchOfItsHyperbola() {
        ParametricCurve arc = ParametricCurve.Spline.Hyperbola(default, new(3, 0, 0), new(0, 2, 0), ParameterSpan.Validated(-0.5, 1.75).ThrowIfFail()).ThrowIfFail();

        Gen.Double[-0.5, 1.75].Sample(at => {
            Vector3D<double> point = arc.At(at);

            Assert.Equal(1d, point.X * point.X / 9 - point.Y * point.Y / 4, 1e-11);
            Assert.True(point.X > 0);
        });
    }

    [Fact]
    public void AnEllipsePastAHalfTurnStaysOnItsEquation() {
        ParametricCurve ellipse = ParametricCurve.Spline.Ellipse(new(1, 1, 0), new(3, 0, 0), new(0, 2, 0), ParameterSpan.Validated(0.3, 0.3 + double.Tau).ThrowIfFail()).ThrowIfFail();

        Gen.Double[0.3, 0.3 + double.Tau].Sample(at => {
            Vector3D<double> point = ellipse.At(at);

            Assert.Equal(1d, (point.X - 1d) * (point.X - 1d) / 9 + (point.Y - 1d) * (point.Y - 1d) / 4, 1e-11);
        });
        Close(ellipse.At(0.3), ellipse.At(0.3 + double.Tau), 1e-12);
    }

    [Fact]
    public void AFiniteAngleCannotAuthorizeAnInfiniteControlPoint()
        => Expect.FailedReason(
            ParametricCurve.Spline.Hyperbola(default, new(double.MaxValue, 0, 0), new(0, 1, 0), ParameterSpan.Validated(0d, 2d).ThrowIfFail()), GeometryReason.OutOfRange);

    // --- [NETS]

    [Fact]
    public void ANetFromPowerCoefficientsEvaluatesThePolynomialItWasGiven()
        => Gen.Int[-10, 10].Array[6].Select(Gen.Double[-2d, 1d], Gen.Double[1d, 5d]).Sample(static (terms, u, v) => {
            ControlNet net = ControlNet.Power(
                [(1, ParameterSpan.Validated(1, 5).ThrowIfFail()), (2, ParameterSpan.Validated(-2, 1).ThrowIfFail())],
                toSeq(terms).Map(static (term, index) => Vector256.Create(0d, term, 0d, index is 0 ? 1d : 0d)).Strict()).ThrowIfFail();
            double expected = terms[0] + terms[1] * v + u * (terms[2] + terms[3] * v + u * (terms[4] + terms[5] * v));

            Assert.Equal(expected, net.At(new(v, u, 0d)).Y, 1e-9);
        });

    [Fact]
    public void AnEvenPowerHasAlternatingControlSignsAcrossTheOriginBeyondBinomialOverflow() {
        const int Degree = 1100;
        Seq<Vector256<double>> powers = toSeq(Enumerable.Range(0, 2 * (Degree + 1))).Map(static index => Vector256.Create(index == 2 * Degree + 1 ? 1d : 0d)).Strict();
        ControlNet net = ControlNet.Power([(1, ParameterSpan.Validated(-2d, 3d).ThrowIfFail()), (Degree, ParameterSpan.Validated(-1d, 1d).ThrowIfFail())], powers).ThrowIfFail();

        Assert.All(Enumerable.Range(0, Degree + 1), row => {
            double sign = int.IsEvenInteger(row) ? 1d : -1d;
            Assert.Equal(-2d * sign, net.Controls[2 * row][0], 1e-12);
            Assert.Equal(3d * sign, net.Controls[2 * row + 1][0], 1e-12);
        });
    }

    [Fact]
    public void InsertingAKnotLeavesARationalPatchWhereItWas() {
        Seq<Vector3D<double>> points = toSeq(from v in Enumerable.Range(0, 3) from u in Enumerable.Range(0, 4) select new Vector3D<double>(u, v, u * v % 3));
        ControlNet net = ControlNet.Bezier([3, 2], points, points.Map(static (_, index) => 1d + index % 4)).ThrowIfFail();
        ControlNet refined = net.Refined(0, 0.3d, 3).Bind(static held => held.Refined(1, 0.6d)).ThrowIfFail();

        Assert.Equal((7, 4), (refined.Axes[0].Count, refined.Axes[1].Count));
        Gen.Double[0d, 1d].Select(Gen.Double[0d, 1d]).Sample((u, v) => Close(net.At(new(u, v, 0d)), refined.At(new(u, v, 0d)), 1e-12));
    }

    // --- [CAGES]

    [Fact]
    public void AControlCountThatWrapsToZeroCannotDescribeAnEmptyCage()
        => Expect.FailedReason(ControlNet.Bezier([int.MaxValue, int.MaxValue, int.MaxValue], []), GeometryReason.Count);

    [Fact]
    public void ALinearControlRampSurvivesDegreesWhoseCentralBinomialsOverflow() {
        const int Degree = 1100;
        Seq<Vector3D<double>> controls = toSeq(
            from plane in Enumerable.Range(0, 4)
            from index in Enumerable.Range(0, Degree + 1)
            select new Vector3D<double>(index / (double)Degree, plane, 1));
        ControlNet volume = ControlNet.Bezier([Degree, 1, 1], controls).ThrowIfFail();
        Vector3D<double>[] parameters = [new(0.5, 0.25, 0.75), new(0.75, 0.25, 0.75)];
        Vector3D<double>[] points = new Vector3D<double>[parameters.Length];

        volume.Sample(parameters, points).ThrowIfFail();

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
        ControlNet cage = ControlNet.Bezier([1, 2, 3], controls).ThrowIfFail();

        Gen.Double[-0.5, 1.5].Array[3].Sample(values => {
            (double u, double v, double w) = (values[0], values[1], values[2]);
            (Vector3D<double> point, _, Vector3D<double> dv, _) = cage.Evaluate(new(u, v, w));

            Close(new(u, u * v * v, v * w * w * w), point, 1e-10);
            Close(new(0d, 2d * u * v, w * w * w), dv, 1e-10);
        });
    }
}
