using Rasm.Geometry.Curves;
using CsCheck;
using MathNet.Numerics;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ParametricCurveTests {
    private static void Close(Vector3D<double> expected, Vector3D<double> actual, double tolerance) => Expect.Close(expected, actual, tolerance, static (a, b) => (a - b).Length());

    // --- [DOMAINS]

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
    public void AClothoidKeepsItsFresnelEndpointWhenTheSourcePolynomialIsReused() {
        Polynomial input = new(0d, 2d);
        ParametricCurve.Intrinsic clothoid = ParametricCurve.Intrinsic.Validated(input, ParameterSpan.Validated(0.5d, 1d).ThrowIfFail()).ThrowIfFail();
        input.Coefficients[1] = 999d;
        const double X = 1d - 1d / 10d + 1d / 216d - 1d / 9360d + 1d / 685440d - 1d / 76204800d;
        const double Y = 1d / 3d - 1d / 42d + 1d / 1320d - 1d / 75600d + 1d / 6894720d;

        Close(new(X, Y, 0), clothoid.At(1d), 1e-8);
    }

    // --- [MEASURES]

    [Fact]
    public void StationsAlongAParabolaLieAtTheLengthsOfItsClosedForm()
        => Gen.Double[0.1d, 4d].Select(Gen.Double[0d, 1d]).Sample(static (slope, share) => {
            ParametricCurve parabola = new ParametricCurve.Function(
                t => new(t, 0.5d * slope * (t * t), DDScalar1<double>.Zero), ParameterSpan.Validated(0d, 2d).ThrowIfFail());
            double Reached(double x) => (x * double.Hypot(1d, slope * x) + double.Asinh(slope * x) / slope) / 2d;
            double target = share * Reached(2d);

            Assert.Equal(target, Reached(parabola.AtLengths([target]).ThrowIfFail()[0].Position.X), 1e-8);
        });

    [Fact]
    public void AnOffsetEllipseKeepsItsDistanceAndTakesItsCurvatureFromTheOffsetRadius()
        => Gen.Double[0d, double.Tau].Select(Gen.Double[-1d, 0.4d]).Sample(static (angle, distance) => {
            ParametricCurve ellipse = ParametricCurve.Harmonic.Validated([(1, new(3d, 0d, 0d), new(0d, 2d, 0d))]).ThrowIfFail();
            CurvePoint at = ellipse.Evaluate(angle);
            CurvePoint moved = ParametricCurve.Offset.Validated(ellipse, distance).ThrowIfFail().Evaluate(angle);

            Assert.Equal(double.Abs(distance), (moved.Position - at.Position).Length(), 1e-10);
            Assert.Equal(1d / at.Curvature - distance, 1d / moved.Curvature, 1e-8);
        });

    [Fact]
    public void AnOffsetFormulaAcceleratesByTheThirdDerivativeOfTheCurveItFollows()
        => Gen.Double[0.1d, 1.9d].Select(Gen.Double[-0.5d, 0.5d]).Sample(static (at, distance) => {
            ParametricCurve chain = new ParametricCurve.Function(
                t => new(t, DDScalar1<double>.Cosh(t), DDScalar1<double>.Zero), ParameterSpan.Validated(0d, 2d).ThrowIfFail());
            (double sech, double tanh) = (1d / double.Cosh(at), double.Tanh(at));

            Close(new(2d * distance * sech * sech * tanh, double.Cosh(at) + distance * sech * (tanh * tanh - sech * sech), 0d),
                ParametricCurve.Offset.Validated(chain, distance).ThrowIfFail().Evaluate(at).Acceleration, 1e-8);
        });

    [Fact]
    public void ACuspCannotBeOffsetAsOneCurve()
        => Expect.FailedReason(ParametricCurve.Offset.Validated(ParametricCurve.Harmonic.Cycloid(2, 1d, 1d).ThrowIfFail(), 0.1d), GeometryReason.Shape);

    [Fact]
    public void TwoCirclesCrossWhereTheirEquationsAgree() {
        static ParametricCurve Circle(double x) => ParametricCurve.Harmonic.Validated([(0, new(x, 0d, 0d), default), (1, new(1d, 0d, 0d), new(0d, 1d, 0d))]).ThrowIfFail();

        Seq<(CurvePoint First, CurvePoint Second)> met = Circle(0d).Crossings(Circle(1d), 1e-4).ThrowIfFail();

        Assert.Equal(2, met.Count);
        Assert.All(met, static pair => {
            Assert.Equal(0.5d, pair.First.Position.X, 1e-4);
            Assert.Equal(double.Sqrt(0.75d), double.Abs(pair.Second.Position.Y), 1e-4);
        });
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(0.5d)]
    public void AFigureEightCrossesItselfOnceWhereverItsSeamLies(double start) {
        ParametricCurve eight = ParametricCurve.Harmonic.Validated([(1, new(1d, 0d, 0d), default), (2, default, new(0d, 1d, 0d))], default,
            ParameterSpan.Validated(start * double.Pi, (start + 2d) * double.Pi).ThrowIfFail()).ThrowIfFail();

        (CurvePoint first, CurvePoint second) = Assert.Single(eight.Crossings(1e-4).ThrowIfFail());

        Close(default, first.Position, 1e-4);
        Close(default, second.Position, 1e-4);
        Assert.Equal(double.Pi, second.Parameter - first.Parameter, 1e-6);
    }

    [Fact]
    public void ACircleAndACuspedArchNeverCrossThemselves() {
        ParametricCurve circle = ParametricCurve.Harmonic.Validated([(1, new(1d, 0d, 0d), new(0d, 1d, 0d))]).ThrowIfFail();
        ParametricCurve arches = ParametricCurve.Harmonic.Cycloid(3, 1d, 1d).ThrowIfFail();

        Assert.Empty(circle.Crossings(1e-4).ThrowIfFail());
        Assert.Empty(arches.Crossings(1e-4).ThrowIfFail());
    }

    // --- [INTERLACING]

    [Fact]
    public void AStrandPassesOverAndUnderInTurnAlongATrefoil() {
        ParametricCurve trefoil = ParametricCurve.Harmonic.Validated([(1, new(0d, 1d, 0d), new(1d, 0d, 0d)), (2, new(0d, -2d, 0d), new(2d, 0d, 0d))]).ThrowIfFail();

        Seq<(ParametricCurve Strand, bool Over)> strands = ParametricCurve.Interlaced([trefoil], 1e-4d).ThrowIfFail();

        Assert.Equal<bool>([false, true, false, true, false, true], strands.Map(static strand => strand.Over));
        Assert.All(trefoil.Crossings(1e-4d).ThrowIfFail(), crossing => Assert.Equal<bool>([false, true], strands
            .Filter(strand => (strand.Strand.Closest(crossing.First.Position, 1e-4d).ThrowIfFail().Position - crossing.First.Position).Norm <= 2d * 1e-4d)
            .Map(static strand => strand.Over).Order()));
    }

    [Fact]
    public void StrandsOfCrossingSquaresKeepTheirCornersWhole() {
        ParametricCurve square = Closed(new(0d, 0d, 0d), new(4d, 0d, 0d), new(4d, 4d, 0d), new(0d, 4d, 0d));
        ParametricCurve shifted = Closed(new(2d, 2d, 0d), new(6d, 2d, 0d), new(6d, 6d, 0d), new(2d, 6d, 0d));

        Seq<(ParametricCurve Strand, bool Over)> strands = ParametricCurve.Interlaced([square, shifted], 1e-4d).ThrowIfFail();

        Assert.Equal<int>([2, 2], strands.CountBy(static strand => strand.Over).Select(static count => count.Value));
        Assert.All(strands, static strand => Assert.False(IsCorner(strand.Strand.At(strand.Strand.Domain.Start)) || IsCorner(strand.Strand.At(strand.Strand.Domain.End))));

        static ParametricCurve Closed(params Seq<Vector3D<double>> corners) => ParametricCurve.Spline.Polyline(corners.Add(corners[0])).ThrowIfFail();

        static bool IsCorner(Vector3D<double> at) => (at.X, at.Y) is (0d or 4d, 0d or 4d) or (2d or 6d, 2d or 6d);
    }
}
