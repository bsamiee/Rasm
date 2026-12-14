using System.Globalization;
using Rasm.Testing;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FieldsTests {

    // --- [BOUNDS]

    [Fact]
    public void BoundsValidatesOrderAndFinitenessAndComputesLatticeOperations() {
        Expect.FailedReason(Bounds.Validated(new(2d, 0d, 0d), new(1d, 1d, 1d)), GeometryReason.Order);
        Expect.FailedReason(Bounds.Validated(new(double.NaN, 0d, 0d), new(1d, 1d, 1d)), GeometryReason.Range);

        Bounds a = Bounds.Validated(new(0d, 0d, 0d), new(2d, 2d, 2d)).ThrowIfFail();
        Bounds b = Bounds.Validated(new(1d, -1d, 0.5d), new(3d, 1d, 4d)).ThrowIfFail();
        Bounds disjoint = Bounds.Validated(new(5d, 5d, 5d), new(6d, 6d, 6d)).ThrowIfFail();

        Bounds joined = a.Union(b);
        TransformsTests.Close(new(0d, -1d, 0d), joined.Min, 1e-12, "union min");
        TransformsTests.Close(new(3d, 2d, 4d), joined.Max, 1e-12, "union max");

        Bounds overlap = a.Intersection(b).IfNone(static () => throw FailException.ForFailure("expected non-empty intersection"));
        TransformsTests.Close(new(1d, 0d, 0.5d), overlap.Min, 1e-12, "intersection min");
        TransformsTests.Close(new(2d, 1d, 2d), overlap.Max, 1e-12, "intersection max");
        Assert.True(a.Intersection(disjoint).IsNone);

        Bounds inflated = a.Inflated(0.5d).ThrowIfFail();
        TransformsTests.Close(new(-0.5d, -0.5d, -0.5d), inflated.Min, 1e-12, "inflated min");
        TransformsTests.Close(new(2.5d, 2.5d, 2.5d), inflated.Max, 1e-12, "inflated max");
        Expect.FailedReason(a.Inflated(-1.5d), GeometryReason.Order);
    }

    [Fact]
    public void BoundsTransformedEnclosesRotatedBoxCorners() {
        Bounds cube = Bounds.Validated(new(0d, 0d, 0d), new(1d, 1d, 1d)).ThrowIfFail();
        double halfRoot2 = double.Sqrt(0.5d);
        AffineMap rotZ45 = AffineMap.Validated(new(halfRoot2, halfRoot2, 0d), new(-halfRoot2, halfRoot2, 0d), new(0d, 0d, 1d), new(0d, 0d, 0d)).ThrowIfFail();
        Bounds transformed = cube.Transformed(rotZ45).ThrowIfFail();

        TransformsTests.Close(new(-halfRoot2, 0d, 0d), transformed.Min, 1e-12, "rotZ45 min");
        TransformsTests.Close(new(halfRoot2, 2d * halfRoot2, 1d), transformed.Max, 1e-12, "rotZ45 max");

        Bounds asymmetric = Bounds.Validated(new(-2d, 1d, -4d), new(3d, 5d, -1d)).ThrowIfFail();
        AffineMap mixed = AffineMap.Validated(new(2d, -1d, 3d), new(-1d, 4d, -2d), new(5d, -3d, 0.5d), new(-7d, 8d, 2d)).ThrowIfFail();
        Bounds sheared = asymmetric.Transformed(mixed).ThrowIfFail();
        TransformsTests.Close(new(-36d, 12d, -16d), sheared.Min, 1e-12, "reflected shear min");
        TransformsTests.Close(new(-7d, 42d, 8.5d), sheared.Max, 1e-12, "reflected shear max");
    }

    // --- [LEAVES]

    [Fact]
    public void HalfSpaceNormalizesExtremeNormalsWithoutOverflowOrUnderflow() {
        Expect.FailedReason(ScalarField.HalfSpace.Validated(new(double.NaN, 0d, 0d), new(1d, 0d, 0d)), GeometryReason.Range);
        Expect.FailedReason(ScalarField.HalfSpace.Validated(new(0d, 0d, 0d), new(0d, 0d, 0d)), GeometryReason.Degenerate);
        Expect.FailedReason(ScalarField.HalfSpace.Validated(new(0d, 0d, 0d), new(double.NaN, 1d, 0d)), GeometryReason.Degenerate);

        ScalarField.HalfSpace huge = ScalarField.HalfSpace.Validated(new(1d, 0d, 0d), new(1e200, 0d, 0d)).ThrowIfFail();
        ScalarField.HalfSpace tiny = ScalarField.HalfSpace.Validated(new(0d, 2d, 0d), new(0d, 1e-200, 0d)).ThrowIfFail();

        TransformsTests.Close(new(1d, 0d, 0d), huge.Normal, 1e-12, "1e200 normal");
        TransformsTests.Close(new(0d, 1d, 0d), tiny.Normal, 1e-12, "1e-200 normal");
        Assert.Equal(4d, huge.Distance(new(5d, 10d, -3d)), 1e-12);
        Assert.Equal(-3d, tiny.Distance(new(7d, -1d, 2d)), 1e-12);
        Assert.True(huge.Bounds.IsNone);
    }

    [Fact]
    public void BallAndBoxComputeExactSignedDistancesInsideOnBoundaryAndOutside() {
        Expect.FailedReason(ScalarField.Ball.Validated(new(double.NaN, 0d, 0d), 1d), GeometryReason.Range);
        Expect.FailedReason(ScalarField.Ball.Validated(new(0d, 0d, 0d), 0d), GeometryReason.Range);

        ScalarField.Ball ball = ScalarField.Ball.Validated(new(1d, 2d, 3d), 5d).ThrowIfFail();
        Assert.Equal(-5d, ball.Distance(new(1d, 2d, 3d)), 1e-12);
        Assert.Equal(0d, ball.Distance(new(6d, 2d, 3d)), 1e-12);
        Assert.Equal(5d, ball.Distance(new(1d, 8d, 11d)), 1e-12);
        Bounds ballBounds = ball.Bounds.IfNone(static () => throw FailException.ForFailure("expected ball bounds"));
        TransformsTests.Close(new(-4d, -3d, -2d), ballBounds.Min, 1e-12, "ball min");
        TransformsTests.Close(new(6d, 7d, 8d), ballBounds.Max, 1e-12, "ball max");

        Bounds extent = Bounds.Validated(new(-1d, -2d, -3d), new(1d, 2d, 3d)).ThrowIfFail();
        ScalarField.Box box = new(extent);
        Assert.Equal(-1d, box.Distance(new(0d, 0d, 0d)), 1e-12);
        Assert.Equal(0d, box.Distance(new(1d, 0d, 0d)), 1e-12);
        Assert.Equal(3d, box.Distance(new(4d, 0d, 0d)), 1e-12);
        Assert.Equal(5d, box.Distance(new(4d, 6d, 0d)), 1e-12);
        Assert.Equal(double.Sqrt(14d), box.Distance(new(2d, 4d, 6d)), 1e-12);
    }

    [Fact]
    public void LevelFieldIsExactOnLinearFieldsAndFiniteAtZeroGradientCriticalPoints() {
        ScalarField.Level plane = new(static p => (3d * p.X) + (4d * p.Y) - 10d);
        Assert.Equal(0d, plane.Distance(new(2d, 1d, 99d)), 1e-12);
        Assert.Equal(1d, plane.Distance(new(5d, 0d, 0d)), 1e-12);

        ScalarField.Level sphere = new(static p => (p.X * p.X) + (p.Y * p.Y) + (p.Z * p.Z) - 4d);
        Assert.Equal(0d, sphere.Distance(new(2d, 0d, 0d)), 1e-12);
        double atOrigin = sphere.Distance(new(0d, 0d, 0d));
        Assert.True(double.IsFinite(atOrigin), string.Create(CultureInfo.InvariantCulture, $"expected finite distance at sphere origin critical point, got {atOrigin}"));
        Assert.True(atOrigin < 0d, string.Create(CultureInfo.InvariantCulture, $"expected negative distance inside sphere at origin, got {atOrigin}"));
    }

    [Fact]
    public void UniformHasConstantDistanceAndRejectsNonFinite() {
        Expect.FailedReason(ScalarField.Uniform.Validated(double.NaN), GeometryReason.Range);
        ScalarField.Uniform uniform = ScalarField.Uniform.Validated(2.5d).ThrowIfFail();
        Assert.Equal(2.5d, uniform.Distance(new(10d, -5d, 3d)), 1e-12);
    }

    [Theory]
    [InlineData(1e-200)]
    [InlineData(1e200)]
    public void FiniteFieldDistancesKeepTheirScaleWhenSquaresAreUnrepresentable(double scale) {
        ScalarField.Ball ball = ScalarField.Ball.Validated(default, scale).ThrowIfFail();
        ScalarField.Box box = new(Bounds.Validated(default, new(scale, scale, scale)).ThrowIfFail());
        ScalarField.Uniform zero = ScalarField.Uniform.Validated(0d).ThrowIfFail();
        ScalarField.Blend blend = ScalarField.Blend.Validated(zero, zero, scale).ThrowIfFail();

        Assert.Equal(4d, ball.Distance(new(3d * scale, 4d * scale, 0d)) / scale, 1e-12);
        Assert.Equal(5d, box.Distance(new(4d * scale, 5d * scale, 0d)) / scale, 1e-12);
        Assert.Equal(-0.25d, blend.Distance(default) / scale, 1e-12);
    }

    // --- [COMBINATORS]

    [Fact]
    public void CombinationIntersectionBoundsDistinguishesDisjointBoundedFromUnbounded() {
        ScalarField.Ball left = ScalarField.Ball.Validated(new(0d, 0d, 0d), 1d).ThrowIfFail();
        ScalarField.Ball right = ScalarField.Ball.Validated(new(10d, 0d, 0d), 1d).ThrowIfFail();
        ScalarField.HalfSpace half = ScalarField.HalfSpace.Validated(new(0d, 0d, 0d), new(1d, 0d, 0d)).ThrowIfFail();

        ScalarField.Combined disjointIntersection = new([left, right], Combination.Intersection);
        ScalarField.Combined unboundedIntersection = new([half], Combination.Intersection);
        ScalarField.Combined emptyIntersection = new([], Combination.Intersection);

        Assert.True(unboundedIntersection.Bounds.IsNone);
        Assert.True(emptyIntersection.Bounds.IsNone);
        Bounds disjointBounds = disjointIntersection.Bounds.IfNone(static () => throw FailException.ForFailure("expected bounded (Some) bounds for intersection of disjoint bounded balls, got None indistinguishable from unbounded"));
        Vector3D<double> span = disjointBounds.Max - disjointBounds.Min;
        Assert.Equal(0d, span.X * span.Y * span.Z, 1e-12);

        ScalarField.Combined unionWithUnbounded = new([left, half], Combination.Union);
        Assert.True(unionWithUnbounded.Bounds.IsNone);
    }

    [Fact]
    public void DifferenceBlendOffsetShellAndMovedRespectExactDistanceAndBoundsRules() {
        ScalarField.Ball a = ScalarField.Ball.Validated(new(0d, 0d, 0d), 2d).ThrowIfFail();
        ScalarField.Ball b = ScalarField.Ball.Validated(new(2d, 0d, 0d), 2d).ThrowIfFail();

        ScalarField.Difference diff = new(a, b);
        Assert.Equal(a.Bounds, diff.Bounds);
        Assert.Equal(2d, diff.Distance(new(2d, 0d, 0d)), 1e-12);

        Expect.FailedReason(ScalarField.Blend.Validated(a, b, 0d), GeometryReason.Range);
        Expect.FailedReason(ScalarField.Blend.Validated(a, b, double.NaN), GeometryReason.Range);
        ScalarField.Blend blend = ScalarField.Blend.Validated(a, b, 2d).ThrowIfFail();
        Assert.Equal(-1.5d, blend.Distance(new(1d, 0d, 0d)), 1e-12);
        Assert.Equal(Some(Bounds.Validated(new(-2.5d, -2.5d, -2.5d), new(4.5d, 2.5d, 2.5d)).ThrowIfFail()), blend.Bounds);

        ScalarField.Uniform grow = ScalarField.Uniform.Validated(0.5d).ThrowIfFail();
        ScalarField.Offset offset = new(a, grow);
        Assert.Equal(-2.5d, offset.Distance(new(0d, 0d, 0d)), 1e-12);
        Assert.Equal(Some(Bounds.Validated(new(-2.5d, -2.5d, -2.5d), new(2.5d, 2.5d, 2.5d)).ThrowIfFail()), offset.Bounds);

        ScalarField.Uniform thick = ScalarField.Uniform.Validated(0.4d).ThrowIfFail();
        ScalarField.Shell shell = new(a, thick);
        Assert.Equal(-0.2d, shell.Distance(new(2d, 0d, 0d)), 1e-12);
        Assert.Equal(1.8d, shell.Distance(new(0d, 0d, 0d)), 1e-12);
        Assert.Equal(Some(Bounds.Validated(new(-2.2d, -2.2d, -2.2d), new(2.2d, 2.2d, 2.2d)).ThrowIfFail()), shell.Bounds);

        AffineMap anisotropic = AffineMap.Validated(new(2d, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), new(0d, 0d, 0d)).ThrowIfFail();
        Expect.FailedReason(ScalarField.Moved.Of(a, anisotropic, 1e-6), GeometryReason.Distortion);

        AffineMap reflectedScaled = AffineMap.Validated(new(-2d, 0d, 0d), new(0d, 2d, 0d), new(0d, 0d, 2d), new(10d, 0d, 0d)).ThrowIfFail();
        ScalarField.Moved moved = ScalarField.Moved.Of(a, reflectedScaled, 1e-6).ThrowIfFail();
        Assert.Equal(-4d, moved.Distance(new(10d, 0d, 0d)), 1e-12);
        Assert.Equal(0d, moved.Distance(new(14d, 0d, 0d)), 1e-12);
        Assert.Equal(Some(Bounds.Validated(new(6d, -4d, -4d), new(14d, 4d, 4d)).ThrowIfFail()), moved.Bounds);
    }
}
