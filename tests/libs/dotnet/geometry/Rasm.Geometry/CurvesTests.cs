using System.Globalization;
using MathNet.Numerics;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CurvesTests {

    // --- [PARAMETER_SPAN]

    [Theory]
    [InlineData(2d, 2d, true)]
    [InlineData(3d, 1d, true)]
    [InlineData(double.NaN, 1d, false)]
    [InlineData(0d, double.PositiveInfinity, false)]
    [InlineData(double.NegativeInfinity, 1d, false)]
    public void ParameterSpanRejectsInvalidOrderAndNonFiniteBounds(double start, double end, bool isOrder) =>
        Expect.FailedReason(ParameterSpan.Validated(start, end), isOrder ? GeometryRule.Order : GeometryRule.Range);

    [Fact]
    public void ParameterSpanRejectsExtremeSpanWhoseLengthOverflowsToInfinity() =>
        Expect.FailedReason(ParameterSpan.Validated(-1e308, 1e308), GeometryRule.Range);

    [Fact]
    public void ParameterSpanComputesExactLength() {
        ParameterSpan span = ParameterSpan.Validated(-2.5d, 7.25d).ThrowIfFail();
        Assert.Equal(9.75d, span.Length, 1e-12);
    }

    // --- [TROCHOID]

    [Fact]
    public void TrochoidLineCycloidMatchesAnalyticFormulaAndCuspJoins() {
        const double Radius = 2.5d;
        AnalyticCurve.Trochoid cycloid = AnalyticCurve.Trochoid.Validated(new Roll.Line(3), Radius, Radius).ThrowIfFail();
        Assert.Equal(4, cycloid.Joins.Count);
        Assert.Equal(0d, cycloid.Joins[0], 1e-12);
        Assert.Equal(3d * double.Tau, cycloid.Joins[3], 1e-12);

        TransformsTests.Close(new(0d, 0d, 0d), cycloid.At(0d), 1e-12, "cycloid cusp t=0");
        TransformsTests.Close(new(Radius * double.Pi, 2d * Radius, 0d), cycloid.At(double.Pi), 1e-12, "cycloid crown t=pi");
        TransformsTests.Close(new(Radius * double.Tau, 0d, 0d), cycloid.At(double.Tau), 1e-12, "cycloid cusp t=tau");
    }

    [Fact]
    public void TrochoidCircleClosesOverGcdPeriodAndRejectsDegenerateInsideCases() {
        AnalyticCurve.Trochoid epicycloid = AnalyticCurve.Trochoid.Validated(new Roll.Circle(6, 4, RollSide.Outside), 1.5d, 1.5d).ThrowIfFail();
        Assert.Equal(4, epicycloid.Joins.Count);
        Assert.Equal(2d * double.Tau, epicycloid.Joins[^1], 1e-12);
        TransformsTests.Close(epicycloid.At(epicycloid.Joins[0]), epicycloid.At(epicycloid.Joins[^1]), 1e-11, "epicycloid closure");

        AnalyticCurve.Trochoid hypocycloid = AnalyticCurve.Trochoid.Validated(new Roll.Circle(4, 1, RollSide.Inside), 1d, 1d).ThrowIfFail();
        Assert.Equal(5, hypocycloid.Joins.Count);
        TransformsTests.Close(new(4d, 0d, 0d), hypocycloid.At(0d), 1e-12, "astroid cusp at t=0");
        TransformsTests.Close(new(0d, 4d, 0d), hypocycloid.At(double.Pi / 2d), 1e-12, "astroid cusp at t=pi/2");

        Expect.FailedReason(AnalyticCurve.Trochoid.Validated(new Roll.Circle(3, 3, RollSide.Inside), 1d, 1d), GeometryRule.Degenerate);
        Expect.FailedReason(AnalyticCurve.Trochoid.Validated(new Roll.Circle(6, 3, RollSide.Inside), 1d, 1d), GeometryRule.Degenerate);
        Expect.FailedReason(AnalyticCurve.Trochoid.Validated(new Roll.Line(0), 1d, 1d), GeometryRule.Count);
        Expect.FailedReason(AnalyticCurve.Trochoid.Validated(new Roll.Line(1), 0d, 1d), GeometryRule.Range);
        Expect.FailedReason(AnalyticCurve.Trochoid.Validated(new Roll.Line(1), 1d, -0.1d), GeometryRule.Range);
    }

    [Fact]
    public void TrochoidRejectsIntMaxValueArchesAndFixedWithoutThrowingOverflowException() {
        Expect.FailedReason(AnalyticCurve.Trochoid.Validated(new Roll.Line(int.MaxValue), 1d, 1d), GeometryRule.Count);
        Expect.FailedReason(AnalyticCurve.Trochoid.Validated(new Roll.Circle(int.MaxValue, 1, RollSide.Outside), 1d, 1d), GeometryRule.Count);
    }

    // --- [HARMONIC]

    [Fact]
    public void HarmonicComputesGcdPeriodAndEvaluatesFourierSum() {
        Seq<HarmonicTerm> terms = [
            new(0, new(1d, -2d, 3d), new(99d, 99d, 99d)),
            new(4, new(2d, 0d, 0d), new(0d, 2d, 0d)),
            new(6, new(0d, 0d, 1d), new(0d, 0d, 0d)),
        ];
        AnalyticCurve.Harmonic curve = AnalyticCurve.Harmonic.Validated(terms).ThrowIfFail();
        Assert.Equal([0d, double.Tau / 2d], curve.Joins);
        TransformsTests.Close(new(3d, -2d, 4d), curve.At(0d), 1e-12, "harmonic t=0");
        TransformsTests.Close(curve.At(0.37d), curve.At(0.37d + curve.Joins[1]), 1e-12, "harmonic periodicity");
    }

    [Fact]
    public void HarmonicRejectsNegativeFrequencyStationaryOnlyAndNonFiniteVectors() {
        Expect.FailedReason(AnalyticCurve.Harmonic.Validated([new(-1, new(1d, 0d, 0d), new(0d, 0d, 0d))]), GeometryRule.Range);
        Expect.FailedReason(AnalyticCurve.Harmonic.Validated([new(0, new(1d, 0d, 0d), new(0d, 0d, 0d))]), GeometryRule.Degenerate);
        Expect.FailedReason(AnalyticCurve.Harmonic.Validated([]), GeometryRule.Degenerate);

        Seq<HarmonicTerm> withNanVector = [
            new(2, new(1d, 0d, 0d), new(0d, 1d, 0d)),
            new(1, new(double.NaN, 0d, 0d), new(0d, 0d, 0d)),
        ];
        Expect.FailedReason(AnalyticCurve.Harmonic.Validated(withNanVector), GeometryRule.Range);

        Seq<HarmonicTerm> withInfVector = [
            new(1, new(double.PositiveInfinity, 0d, 0d), new(0d, 0d, 0d)),
        ];
        Expect.FailedReason(AnalyticCurve.Harmonic.Validated(withInfVector), GeometryRule.Range);
    }

    // --- [SUPERFORMULA]

    [Fact]
    public void SuperformulaReducesToUnitCircleAndPlacesCuspJoinsForSmallExponents() {
        AnalyticCurve.Superformula circle = AnalyticCurve.Superformula.Validated(4, 1, 2d, 2d, 2d, 1d, 1d).ThrowIfFail();
        Assert.Equal([0d, double.Tau], circle.Joins);
        for (int step = 0; step <= 8; step++) {
            double angle = step * double.Tau / 8d;
            TransformsTests.Close(new(double.Cos(angle), double.Sin(angle), 0d), circle.At(angle), 1e-12, string.Create(CultureInfo.InvariantCulture, $"unit circle angle={angle}"));
        }

        AnalyticCurve.Superformula cuspedBoth = AnalyticCurve.Superformula.Validated(4, 1, 1d, 0.5d, 0.5d, 1d, 1d).ThrowIfFail();
        Assert.Equal(5, cuspedBoth.Joins.Count);
        Assert.Equal(0d, cuspedBoth.Joins[0], 1e-12);
        Assert.Equal(double.Tau, cuspedBoth.Joins[^1], 1e-12);

        AnalyticCurve.Superformula cuspedN2Only = AnalyticCurve.Superformula.Validated(4, 1, 1d, 0.5d, 2d, 1d, 1d).ThrowIfFail();
        Assert.Equal(4, cuspedN2Only.Joins.Count);
    }

    [Theory]
    [InlineData(0, 1, 1d, 1d, 1d, 1d, 1d, true)]
    [InlineData(1, 0, 1d, 1d, 1d, 1d, 1d, true)]
    [InlineData(4, 1, 0d, 1d, 1d, 1d, 1d, false)]
    [InlineData(4, 1, double.NaN, 1d, 1d, 1d, 1d, false)]
    [InlineData(4, 1, 1d, double.PositiveInfinity, 1d, 1d, 1d, false)]
    [InlineData(4, 1, 1d, 1d, double.PositiveInfinity, 1d, 1d, false)]
    [InlineData(4, 1, 1d, 1d, 1d, double.PositiveInfinity, 1d, false)]
    [InlineData(4, 1, 1d, 1d, 1d, 1d, double.PositiveInfinity, false)]
    [InlineData(4, 1, 1d, -1d, 1d, 1d, 1d, false)]
    public void SuperformulaRejectsInvalidCountsZeroAndNonFiniteExponentsOrRadii(
        int num, int den, double n1, double n2, double n3, double a, double b, bool isCount) =>
        Expect.FailedReason(
            AnalyticCurve.Superformula.Validated(num, den, n1, n2, n3, a, b),
            isCount ? GeometryRule.Count : GeometryRule.Range);

    // --- [INTRINSIC]

    [Fact]
    public void IntrinsicConstantCurvatureTracesCircleOfReciprocalRadius() {
        const double Curvature = 0.5d;
        const double Radius = 1d / Curvature;
        ParameterSpan length = ParameterSpan.Validated(0d, double.Pi * Radius).ThrowIfFail();
        AnalyticCurve.Intrinsic arc = new(new Polynomial(Curvature), length);

        Assert.Equal([0d, double.Pi * Radius], arc.Joins);
        TransformsTests.Close(new(0d, 0d, 0d), arc.At(0d), 1e-12, "circle start");
        TransformsTests.Close(new(Radius, Radius, 0d), arc.At(0.5d * double.Pi * Radius), 1e-10, "circle quarter turn");
        TransformsTests.Close(new(0d, 2d * Radius, 0d), arc.At(double.Pi * Radius), 1e-10, "circle half turn");
    }

    [Fact]
    public void IntrinsicLinearCurvatureMatchesFresnelClothoidSeriesAndDefensivelyCopiesPolynomial() {
        Polynomial input = new(0d, 2d);
        ParameterSpan span = ParameterSpan.Validated(0.5d, 1d).ThrowIfFail();
        AnalyticCurve.Intrinsic clothoid = new(input, span);
        input.Coefficients[1] = 999d;
        Assert.Equal(2d, clothoid.Curvature.Coefficients[1]);

        const double S = 1d;
        const double ExpectedX = 1d - (1d / 10d) + (1d / 216d) - (1d / 9360d) + (1d / 685440d) - (1d / 76204800d);
        const double ExpectedY = (1d / 3d) - (1d / 42d) + (1d / 1320d) - (1d / 75600d) + (1d / 6894720d);
        TransformsTests.Close(new(ExpectedX, ExpectedY, 0d), clothoid.At(S), 1e-8, "clothoid Fresnel series at s=1");
        Assert.Equal([0.5d, 1d], clothoid.Joins);
    }
}
