using System.Globalization;
using Rasm.Testing;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TransformsTests {

    // --- [VALIDATION]

    public static TheoryData<string, double[], double[], double[], double[]> NonFiniteCases { get; } = new() {
        { "nan-x", [double.NaN, 0d, 0d], [0d, 1d, 0d], [0d, 0d, 1d], [0d, 0d, 0d] },
        { "pos-inf-y", [1d, 0d, 0d], [0d, double.PositiveInfinity, 0d], [0d, 0d, 1d], [0d, 0d, 0d] },
        { "neg-inf-z", [1d, 0d, 0d], [0d, 1d, 0d], [0d, 0d, double.NegativeInfinity], [0d, 0d, 0d] },
        { "nan-translation", [1d, 0d, 0d], [0d, 1d, 0d], [0d, 0d, 1d], [0d, double.NaN, 0d] },
    };

    public static TheoryData<string, double[], double[], double[]> SingularCases { get; } = new() {
        { "zero-matrix", [0d, 0d, 0d], [0d, 0d, 0d], [0d, 0d, 0d] },
        { "rank-1-collinear", [1d, 2d, 3d], [2d, 4d, 6d], [-3d, -6d, -9d] },
        { "rank-2-coplanar", [1d, 0d, 0d], [0d, 1d, 0d], [2d, 3d, 0d] },
        { "determinant-underflow-1e-120", [1e-120, 0d, 0d], [0d, 1e-120, 0d], [0d, 0d, 1e-120] },
    };

    [Theory]
    [MemberData(nameof(NonFiniteCases))]
    public void ValidatedRejectsNonFiniteVectorsWithRange(string label, double[] x, double[] y, double[] z, double[] translation) {
        Fin<AffineMap> result = AffineMap.Validated(Vec(x), Vec(y), Vec(z), Vec(translation));
        Fault<GeometryRule> fault = Expect.FailedReason(result, GeometryRule.Range);
        Assert.NotNull(fault.Subject);
        Assert.False(string.IsNullOrEmpty(label));
    }

    [Theory]
    [MemberData(nameof(SingularCases))]
    public void ValidatedRejectsSingularMapsWithSingular(string label, double[] x, double[] y, double[] z) {
        Fin<AffineMap> result = AffineMap.Validated(Vec(x), Vec(y), Vec(z), new(1d, 2d, 3d));
        Fault<GeometryRule> fault = Expect.FailedReason(result, GeometryRule.Singular);
        Assert.NotNull(fault.Subject);
        Assert.False(string.IsNullOrEmpty(label));
    }

    // --- [APPLICATION]

    [Fact]
    public void ApplyTransformsUsingColumnMajorBasisAndTranslation() {
        AffineMap map = AffineMap.Validated(new(2d, 1d, 0d), new(-1d, 3d, 4d), new(0d, -2d, 5d), new(10d, -20d, 30d)).ThrowIfFail();
        Vector3D<double> point = new(3d, -2d, 4d);
        Vector3D<double> expected = new(
            (2d * 3d) + (-1d * -2d) + (0d * 4d) + 10d,
            (1d * 3d) + (3d * -2d) + (-2d * 4d) + -20d,
            (0d * 3d) + (4d * -2d) + (5d * 4d) + 30d);
        Close(expected, map.Apply(point), 1e-12, "column-major apply");
    }

    [Fact]
    public void InverseRecoversOriginalPointForRotationScaleShearAndTranslation() {
        AffineMap map = AffineMap.Validated(new(0d, -2d, 1d), new(3d, 0d, -1d), new(1d, 2d, 4d), new(-7d, 11d, 5d)).ThrowIfFail();
        AffineMap inverse = map.Inverse();
        Vector3D<double> point = new(4.5d, -2.25d, 8.75d);
        Close(point, inverse.Apply(map.Apply(point)), 1e-12, "inverse(map(p))");
        Close(point, map.Apply(inverse.Apply(point)), 1e-12, "map(inverse(p))");
    }

    [Fact]
    public void HalfTurnRotationIsSelfInverse() {
        AffineMap halfTurn = AffineMap.Validated(new(-1d, 0d, 0d), new(0d, -1d, 0d), new(0d, 0d, 1d), new(0d, 0d, 0d)).ThrowIfFail();
        AffineMap squared = halfTurn.Then(halfTurn).ThrowIfFail();
        Vector3D<double> point = new(3d, -5d, 7d);
        Close(point, squared.Apply(point), 1e-12, "180-degree squared");
        Close(new(-3d, 5d, 7d), halfTurn.Apply(point), 1e-12, "180-degree apply");
    }

    [Fact]
    public void ThenAppliesFirstMapBeforeNextMap() {
        AffineMap translate = AffineMap.Validated(new(1d, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), new(5d, -3d, 2d)).ThrowIfFail();
        AffineMap rotateZ90 = AffineMap.Validated(new(0d, 1d, 0d), new(-1d, 0d, 0d), new(0d, 0d, 1d), new(0d, 0d, 0d)).ThrowIfFail();
        AffineMap composed = translate.Then(rotateZ90).ThrowIfFail();
        Vector3D<double> point = new(1d, 2d, 3d);
        Close(new(1d, 6d, 5d), composed.Apply(point), 1e-12, "translate then rotateZ90");
        Close(rotateZ90.Apply(translate.Apply(point)), composed.Apply(point), 1e-12, "composition equivalence");
    }

    // --- [UNIFORM_SCALE]

    [Fact]
    public void UniformScaleExtractsFactorForPositiveUniformScaleAndReflection() {
        double halfRoot2 = double.Sqrt(0.5d);
        AffineMap scaled = AffineMap.Validated(
            new(3d * halfRoot2, 3d * halfRoot2, 0d),
            new(-3d * halfRoot2, 3d * halfRoot2, 0d),
            new(0d, 0d, 3d),
            new(4d, -5d, 6d)).ThrowIfFail();
        AffineMap reflected = AffineMap.Validated(
            new(-2.5d, 0d, 0d),
            new(0d, 2.5d, 0d),
            new(0d, 0d, 2.5d),
            new(1d, 2d, 3d)).ThrowIfFail();

        double scaledFactor = scaled.UniformScale(1e-9).IfNone(static () => throw FailException.ForFailure("expected uniform scale for rigid+scale"));
        double reflectedFactor = reflected.UniformScale(1e-9).IfNone(static () => throw FailException.ForFailure("expected uniform scale for reflection"));
        Assert.Equal(3d, scaledFactor, 1e-12);
        Assert.Equal(2.5d, reflectedFactor, 1e-12);
    }

    [Fact]
    public void UniformScaleRejectsAnisotropicShearNegativeAndNanTolerance() {
        AffineMap anisotropic = AffineMap.Validated(new(2d, 0d, 0d), new(0d, 3d, 0d), new(0d, 0d, 2d), new(0d, 0d, 0d)).ThrowIfFail();
        AffineMap shear = AffineMap.Validated(new(1d, 0d, 0d), new(0.5d, 1d, 0d), new(0d, 0d, 1d), new(0d, 0d, 0d)).ThrowIfFail();
        AffineMap unitMap = AffineMap.Validated(new(1d, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), new(0d, 0d, 0d)).ThrowIfFail();

        Assert.True(anisotropic.UniformScale(0.1d).IsNone);
        Assert.True(anisotropic.UniformScale(0.51d).IsSome);
        Assert.True(shear.UniformScale(1e-3).IsNone);
        Assert.True(unitMap.UniformScale(-1e-9).IsNone);
        Assert.True(unitMap.UniformScale(double.NaN).IsNone);
    }

    // --- [ASSERTIONS]

    private static Vector3D<double> Vec(double[] v) => new(v[0], v[1], v[2]);

    internal static void Close(Vector3D<double> expected, Vector3D<double> actual, double tolerance, string context) {
        double error = (expected - actual).Length();
        if (!double.IsFinite(error) || error > tolerance)
            throw FailException.ForFailure(string.Create(CultureInfo.InvariantCulture, $"{context}: expected ({expected.X}, {expected.Y}, {expected.Z}), got ({actual.X}, {actual.Y}, {actual.Z}), distance {error} > {tolerance}"));
    }
}
