using System.Globalization;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class BezierTests {

    // --- [HERMITE]

    [Fact]
    public void ThroughRejectsFewerThanTwoStationsAndMatchesCubicEndpointsAndTangents() {
        Expect.FailedReason(HermiteSpline.Through([]), GeometryReason.Count);
        Expect.FailedReason(HermiteSpline.Through([new(new(0d, 0d, 0d), new(1d, 0d, 0d), new(1d, 0d, 0d))]), GeometryReason.Count);
        Expect.FailedReason(HermiteSpline.Tcb([new(0d, 0d, 0d)], 0d, 0d, 0d, closed: false), GeometryReason.Count);

        HermiteStation first = new(new(0d, 0d, 0d), new(0d, 0d, 0d), new(3d, 6d, 0d));
        HermiteStation second = new(new(4d, 2d, -1d), new(6d, -3d, 9d), new(0d, 0d, 0d));
        HermiteSpline spline = HermiteSpline.Through([first, second]).ThrowIfFail();

        CubicBezier span = Assert.Single(spline.Spans);
        TransformsTests.Close(first.Point, span.Start, 1e-12, "start point");
        TransformsTests.Close(new(1d, 2d, 0d), span.StartControl, 1e-12, "start control P0 + Out/3");
        TransformsTests.Close(new(2d, 3d, -4d), span.EndControl, 1e-12, "end control P1 - In/3");
        TransformsTests.Close(second.Point, span.End, 1e-12, "end point");
    }

    [Fact]
    public void TcbCatmullRomMatchesHalfChordTangentsAndC1Continuity() {
        Seq<Vector3D<double>> points = [new(0d, 0d, 0d), new(1d, 2d, 0d), new(3d, 1d, 1d), new(5d, 4d, -1d)];
        HermiteSpline open = HermiteSpline.Tcb(points, 0d, 0d, 0d, closed: false).ThrowIfFail();
        Assert.Equal(3, open.Spans.Count);

        TransformsTests.Close(points[1] + ((points[2] - points[0]) / 6d), open.Spans[1].StartControl, 1e-12, "Catmull-Rom interior tangent");
        TransformsTests.Close(open.Spans[0].End, open.Spans[1].Start, 1e-12, "C0 continuity");
        TransformsTests.Close(open.Spans[0].End - open.Spans[0].EndControl, open.Spans[1].StartControl - open.Spans[1].Start, 1e-12, "C1 continuity");
    }

    [Fact]
    public void TcbTensionOneCollapsesControlHandlesAndClosedWrapsLastToFirst() {
        Seq<Vector3D<double>> points = [new(0d, 0d, 0d), new(2d, 0d, 0d), new(2d, 2d, 0d)];
        HermiteSpline taut = HermiteSpline.Tcb(points, 1d, 0d, 0d, closed: false).ThrowIfFail();
        Assert.All(taut.Spans, static span => {
            TransformsTests.Close(span.Start, span.StartControl, 1e-12, "tension=1 start handle");
            TransformsTests.Close(span.End, span.EndControl, 1e-12, "tension=1 end handle");
        });

        HermiteSpline loop = HermiteSpline.Tcb(points, 0d, 0d, 0d, closed: true).ThrowIfFail();
        Assert.Equal(3, loop.Spans.Count);
        TransformsTests.Close(points[0], loop.Spans[2].End, 1e-12, "closed wrap end");
        TransformsTests.Close(loop.Spans[2].End - loop.Spans[2].EndControl, loop.Spans[0].StartControl - loop.Spans[0].Start, 1e-12, "closed C1 wrap");

        HermiteSpline twoPointClosed = HermiteSpline.Tcb([new(0d, 0d, 0d), new(2d, 0d, 0d)], 0d, 0d, 0d, closed: true).ThrowIfFail();
        Assert.Equal(2, twoPointClosed.Spans.Count);
    }

    [Theory]
    [InlineData(double.NaN, 0d, 0d)]
    [InlineData(0d, double.PositiveInfinity, 0d)]
    [InlineData(0d, 0d, double.NegativeInfinity)]
    public void TcbRejectsNonFiniteParameters(double tension, double continuity, double bias)
        => Expect.FailedReason(HermiteSpline.Tcb([new(0d, 0d, 0d), new(1d, 0d, 0d)], tension, continuity, bias, closed: false), GeometryReason.Range);

    // --- [CONICS]

    [Theory]
    [InlineData(0d)]
    [InlineData(1d)]
    [InlineData(-0.25d)]
    [InlineData(1.25d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void ConicRhoRejectsEndpointsOutsideZeroOneAndNonFinite(double value)
        => Expect.FailedReason(ConicRho.Validated(value), GeometryReason.Range);

    [Theory]
    [InlineData(double.Epsilon, double.Epsilon)]
    [InlineData(0.5d, 1d)]
    [InlineData(0.9999999999999999d, 9007199254740991d)]
    public void ConicRhoAcceptsOpenUnitIntervalBoundariesAndMapsWeight(double rho, double weight) {
        RationalQuadratic arc = RationalQuadratic.Rho(new(0d, 0d, 0d), new(1d, 2d, 0d), new(2d, 0d, 0d), ConicRho.Validated(rho).ThrowIfFail());
        Assert.Equal(weight, arc.Weight);
    }

    [Fact]
    public void HyperbolaSatisfiesImplicitEquationAcrossParameterRange() {
        const double A = 3d;
        const double B = 2d;
        ParameterSpan span = ParameterSpan.Validated(-1.2d, 1.8d).ThrowIfFail();
        RationalQuadratic arc = RationalQuadratic.Hyperbola(A, B, span).ThrowIfFail();

        Assert.All(Enumerable.Range(0, 11), step => {
            double t = step / 10d;
            Vector3D<double> point = EvaluateRationalQuadratic(arc, t);
            double xRatio = point.X / A;
            double yRatio = point.Y / B;
            double implicitResidual = (xRatio * xRatio) - (yRatio * yRatio) - 1d;
            Assert.True(double.Abs(implicitResidual) <= 1e-11, string.Create(CultureInfo.InvariantCulture, $"t={t}: residual {implicitResidual} at ({point.X}, {point.Y})"));
            Assert.True(point.X > 0d, string.Create(CultureInfo.InvariantCulture, $"t={t}: expected right branch X > 0, got {point.X}"));
        });
    }

    [Theory]
    [InlineData(0d, 1d)]
    [InlineData(-2d, 1d)]
    [InlineData(1d, 0d)]
    [InlineData(double.NaN, 1d)]
    [InlineData(1d, double.PositiveInfinity)]
    public void HyperbolaRejectsInvalidSemiAxes(double a, double b)
        => Expect.FailedReason(RationalQuadratic.Hyperbola(a, b, ParameterSpan.Validated(-1d, 1d).ThrowIfFail()), GeometryReason.Range);

    [Theory]
    [InlineData(-800d, 800d)]
    [InlineData(0d, 1500d)]
    [InlineData(710d, 711d)]
    public void HyperbolaRejectsSpansThatOverflowCoshOrBranchCoordinates(double start, double end) {
        ParameterSpan span = ParameterSpan.Validated(start, end).ThrowIfFail();
        Expect.FailedReason(RationalQuadratic.Hyperbola(2d, 3d, span), GeometryReason.Range);
    }

    // --- [PATCHES_AND_VOLUMES]

    [Fact]
    public void HomogeneousGridRejectsDegenerateOrMismatchedShapesAndClonesMatrices() {
        Matrix<double> singleRow = Matrix<double>.Build.Dense(1, 2, 1d);
        Matrix<double> twoByTwo = Matrix<double>.Build.Dense(2, 2, 1d);
        Matrix<double> twoByThree = Matrix<double>.Build.Dense(2, 3, 1d);

        Expect.FailedReason(HomogeneousGrid.Validated(singleRow, singleRow, singleRow, singleRow), GeometryReason.Shape);
        Expect.FailedReason(HomogeneousGrid.Validated(twoByTwo, twoByThree, twoByTwo, twoByTwo), GeometryReason.Shape);

        Matrix<double> x = Matrix<double>.Build.DenseOfRowArrays([1d, 2d], [3d, 4d]);
        HomogeneousGrid grid = HomogeneousGrid.Validated(x, twoByTwo, twoByTwo, twoByTwo).ThrowIfFail();
        x[0, 0] = 999d;
        Assert.Equal(1d, grid.X[0, 0]);
        Matrix<double> read = grid.X;
        read[0, 0] = -999d;
        Assert.Equal(1d, grid.X[0, 0]);
    }

    [Fact]
    public void PolynomialPatchBernsteinNetMatchesPowerBasisEvaluation() {
        Matrix<double> px = Matrix<double>.Build.DenseOfRowArrays([1d, -0.5d, 0.25d], [2d, 0.75d, -0.1d], [-0.5d, 0.3d, 0.2d]);
        Matrix<double> py = Matrix<double>.Build.DenseOfRowArrays([-1d, 1.5d, 0.1d], [0.4d, -0.2d, 0.8d], [0.6d, -0.4d, 0.3d]);
        Matrix<double> pz = Matrix<double>.Build.DenseOfRowArrays([0.5d, 0.2d, -0.3d], [-0.1d, 0.9d, 0.4d], [0.2d, 0.1d, -0.5d]);
        Matrix<double> pw = Matrix<double>.Build.DenseOfRowArrays([1d, 0.1d, 0.05d], [0.05d, 0.02d, 0.01d], [0.02d, 0.01d, 0.005d]);

        ParameterSpan uSpan = ParameterSpan.Validated(-0.5d, 1.5d).ThrowIfFail();
        ParameterSpan vSpan = ParameterSpan.Validated(0.25d, 2.25d).ThrowIfFail();
        PolynomialPatch patch = new(HomogeneousGrid.Validated(px, py, pz, pw).ThrowIfFail(), uSpan, vSpan);
        HomogeneousGrid net = patch.Net;

        Assert.All(from iu in Enumerable.Range(0, 5)
                   from iv in Enumerable.Range(0, 5)
                   select (Su: iu / 4d, Sv: iv / 4d), sample => {
                       double u = uSpan.Start + (sample.Su * uSpan.Length);
                       double v = vSpan.Start + (sample.Sv * vSpan.Length);
                       Assert.Equal(EvalPower(px, u, v), EvalBernstein(net.X, sample.Su, sample.Sv), 1e-11);
                       Assert.Equal(EvalPower(py, u, v), EvalBernstein(net.Y, sample.Su, sample.Sv), 1e-11);
                       Assert.Equal(EvalPower(pz, u, v), EvalBernstein(net.Z, sample.Su, sample.Sv), 1e-11);
                       Assert.Equal(EvalPower(pw, u, v), EvalBernstein(net.W, sample.Su, sample.Sv), 1e-11);
                   });
    }

    [Fact]
    public void BezierVolumeValidatesControlCountAndEvaluatesMixedDegrees() {
        Seq<double> alongU = [0d, 2d];
        Seq<double> alongV = [0d, -2d, 3d];
        Seq<double> alongW = [0d, 1d, 0d, 5d];
        Seq<Vector3D<double>> controls = from z in alongW from y in alongV from x in alongU select new Vector3D<double>(x, y, z);
        (int u, int v, int w) = (alongU.Count - 1, alongV.Count - 1, alongW.Count - 1);
        Expect.FailedReason(BezierVolume.Validated(0, v, w, controls), GeometryReason.Range);
        Expect.FailedReason(BezierVolume.Validated(u, v, w, controls.Init), GeometryReason.Count);
        Expect.FailedReason(BezierVolume.Validated(int.MaxValue, int.MaxValue, int.MaxValue, controls), GeometryReason.Count);

        BezierVolume volume = BezierVolume.Validated(u, v, w, controls).ThrowIfFail();
        TransformsTests.Close(new(0d, 0d, 0d), volume.At(new(0d, 0d, 0d)), 1e-12, "origin corner");
        TransformsTests.Close(new(2d, 3d, 5d), volume.At(new(1d, 1d, 1d)), 1e-12, "far corner");
        TransformsTests.Close(new(0.5d, -0.25d, 2.25d), volume.At(new(0.25d, 0.5d, 0.75d)), 1e-12, "mixed-degree interior");
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(0.5d)]
    [InlineData(1d)]
    [InlineData(-0.00025d)]
    [InlineData(1.00025d)]
    public void HighDegreeVolumeReproducesAnAffineMap(double u) {
        const int Degree = 1100;
        Seq<Vector3D<double>> controls = toSeq(
            from w in Enumerable.Range(0, 2)
            from v in Enumerable.Range(0, 2)
            from i in Enumerable.Range(0, Degree + 1)
            select new Vector3D<double>(i / (double)Degree, v + 2d, -w));
        BezierVolume volume = BezierVolume.Validated(Degree, 1, 1, controls).ThrowIfFail();

        TransformsTests.Close(new(u, 2.25d, -0.75d), volume.At(new(u, 0.25d, 0.75d)), 1e-10, "affine volume reproduction");
    }

    [Fact]
    public void HighDegreePatchPreservesTheBlossomOfAnEvenMonomialAcrossZero() {
        const int Degree = 1100;
        Matrix<double> power = Matrix<double>.Build.Dense(Degree + 1, 2, static (row, column) => (row, column) is (Degree, 1) ? 1d : 0d);
        HomogeneousGrid grid = HomogeneousGrid.Validated(power, power, power, power).ThrowIfFail();
        HomogeneousGrid net = new PolynomialPatch(grid, ParameterSpan.Validated(-1d, 1d).ThrowIfFail(), ParameterSpan.Validated(-2d, 3d).ThrowIfFail()).Net;
        Matrix<double> x = net.X;

        Assert.All(Enumerable.Range(0, Degree + 1), row => {
            double sign = int.IsEvenInteger(row) ? 1d : -1d;
            Assert.Equal(-2d * sign, x[row, 0], 1e-12);
            Assert.Equal(3d * sign, x[row, 1], 1e-12);
        });
    }

    // --- [ORACLES]

    private static Vector3D<double> EvaluateRationalQuadratic(RationalQuadratic arc, double t) {
        double oneMinus = 1d - t;
        double b0 = oneMinus * oneMinus;
        double b1 = 2d * oneMinus * t * arc.Weight;
        double b2 = t * t;
        return ((arc.Start * b0) + (arc.Apex * b1) + (arc.End * b2)) / (b0 + b1 + b2);
    }

    internal static double EvalPower(Matrix<double> coefficients, double u, double v)
        => (from i in Enumerable.Range(0, coefficients.RowCount)
            from j in Enumerable.Range(0, coefficients.ColumnCount)
            select coefficients[i, j] * double.Pow(u, i) * double.Pow(v, j)).Sum();

    internal static double EvalBernstein(Matrix<double> control, double u, double v) {
        int m = control.RowCount - 1;
        int n = control.ColumnCount - 1;
        return (from i in Enumerable.Range(0, m + 1)
                let bu = SpecialFunctions.Binomial(m, i) * double.Pow(u, i) * double.Pow(1d - u, m - i)
                from j in Enumerable.Range(0, n + 1)
                let bv = SpecialFunctions.Binomial(n, j) * double.Pow(v, j) * double.Pow(1d - v, n - j)
                select control[i, j] * bu * bv).Sum();
    }
}
