using System.Globalization;
using Rasm.Testing;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TransformsTests {

    // --- [VALIDATION]

    public static TheoryData<double[], double[], double[], double[]> NonFiniteCases { get; } = new() {
        { [double.NaN, 0d, 0d], [0d, 1d, 0d], [0d, 0d, 1d], [0d, 0d, 0d] },
        { [1d, 0d, 0d], [0d, double.PositiveInfinity, 0d], [0d, 0d, 1d], [0d, 0d, 0d] },
        { [1d, 0d, 0d], [0d, 1d, 0d], [0d, 0d, double.NegativeInfinity], [0d, 0d, 0d] },
        { [1d, 0d, 0d], [0d, 1d, 0d], [0d, 0d, 1d], [0d, double.NaN, 0d] },
    };

    public static TheoryData<double[], double[], double[]> SingularCases { get; } = new() {
        { [0d, 0d, 0d], [0d, 0d, 0d], [0d, 0d, 0d] },
        { [1d, 2d, 3d], [2d, 4d, 6d], [-3d, -6d, -9d] },
        { [1d, 0d, 0d], [0d, 1d, 0d], [2d, 3d, 0d] },
    };

    [Theory]
    [MemberData(nameof(NonFiniteCases))]
    public void ValidatedRejectsNonFiniteVectorsWithRange(double[] x, double[] y, double[] z, double[] translation)
        => Expect.FailedReason(AffineMap.Validated(Vec(x), Vec(y), Vec(z), Vec(translation)), GeometryReason.Range);

    [Theory]
    [MemberData(nameof(SingularCases))]
    public void ValidatedRejectsSingularMapsWithSingular(double[] x, double[] y, double[] z)
        => Expect.FailedReason(AffineMap.Validated(Vec(x), Vec(y), Vec(z), new(1d, 2d, 3d)), GeometryReason.Singular);

    [Fact]
    public void ValidatedRejectsMapsWithUnrepresentableInverseTranslation()
        => Expect.FailedReason(AffineMap.Validated(new(1e-300, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), new(1e100, 0d, 0d)), GeometryReason.Singular);

    // --- [APPLICATION]

    [Fact]
    public void ApplyTransformsUsingColumnMajorBasisAndTranslation() {
        AffineMap map = AffineMap.Validated(new(2d, 1d, 0d), new(-1d, 3d, 4d), new(0d, -2d, 5d), new(10d, -20d, 30d)).ThrowIfFail();
        Close(new(18d, -31d, 42d), map.Apply(new(3d, -2d, 4d)), 1e-12, "column-major apply");
    }

    [Fact]
    public void InverseRecoversOriginalPointForRotationScaleShearAndTranslation() {
        AffineMap map = AffineMap.Validated(new(0.1d, -2d, 1d), new(3d, 0.3d, -1d), new(1d, 2d, 4d), new(-7d, 11d, 5d)).ThrowIfFail();
        AffineMap inverse = map.Inverse();
        Vector3D<double> point = new(4.5d, -2.25d, 8.75d);
        Assert.Equal(map, inverse.Inverse());
        Close(point, inverse.Apply(map.Apply(point)), 1e-12, "inverse(map(p))");
        Close(point, map.Apply(inverse.Apply(point)), 1e-12, "map(inverse(p))");
    }

    [Fact]
    public void ThenAppliesFirstMapBeforeNextMap() {
        AffineMap translate = AffineMap.Validated(new(1d, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), new(5d, -3d, 2d)).ThrowIfFail();
        AffineMap rotateZ90 = AffineMap.Validated(new(0d, 1d, 0d), new(-1d, 0d, 0d), new(0d, 0d, 1d), new(0d, 0d, 0d)).ThrowIfFail();
        AffineMap composed = translate.Then(rotateZ90).ThrowIfFail();
        Vector3D<double> point = new(1d, 2d, 3d);
        Close(new(1d, 6d, 5d), composed.Apply(point), 1e-12, "translate then rotateZ90");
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

    [Theory]
    [InlineData(1e-120)]
    [InlineData(1e120)]
    public void UniformScaleAndInverseRemainFiniteWhenDeterminantUnderflowsOrOverflows(double scale) {
        AffineMap map = AffineMap.Validated(new(scale, 0d, 0d), new(0d, -scale, 0d), new(0d, 0d, scale), new(0d, 0d, 0d)).ThrowIfFail();
        double factor = map.UniformScale(1e-9).IfNone(static () => throw FailException.ForFailure("expected uniform scale"));
        Assert.Equal(1d, factor / scale, 1e-12);
        Vector3D<double> point = new(2d, -3d, 5d);
        Close(point, map.Inverse().Apply(map.Apply(point)), 1e-12, "inverse at extreme scale");
    }

    [Fact]
    public void UniformScaleRejectsAnisotropicShearAndInvalidTolerance() {
        AffineMap anisotropic = AffineMap.Validated(new(2d, 0d, 0d), new(0d, 3d, 0d), new(0d, 0d, 2d), new(0d, 0d, 0d)).ThrowIfFail();
        AffineMap shear = AffineMap.Validated(new(1d, 0d, 0d), new(0.5d, 1d, 0d), new(0d, 0d, 1d), new(0d, 0d, 0d)).ThrowIfFail();
        AffineMap unitMap = AffineMap.Validated(new(1d, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), new(0d, 0d, 0d)).ThrowIfFail();

        Assert.True(anisotropic.UniformScale(0.1d).IsNone);
        Assert.Equal(double.Cbrt(12d), anisotropic.UniformScale(0.51d).IfNone(static () => throw FailException.ForFailure("expected anisotropic scale within 0.51 tolerance")), 1e-12);
        Assert.True(shear.UniformScale(1e-3).IsNone);
        Assert.True(unitMap.UniformScale(-1e-9).IsNone);
        Assert.True(unitMap.UniformScale(double.NaN).IsNone);
        Assert.True(unitMap.UniformScale(double.PositiveInfinity).IsNone);
    }

    // --- [ASSERTIONS]

    private static Vector3D<double> Vec(double[] v) => new(v[0], v[1], v[2]);

    internal static void Close(Vector3D<double> expected, Vector3D<double> actual, double tolerance, string context) {
        double error = (expected - actual).Length();
        Assert.True(double.IsFinite(error) && error <= tolerance,
            string.Create(CultureInfo.InvariantCulture, $"{context}: expected ({expected.X}, {expected.Y}, {expected.Z}), got ({actual.X}, {actual.Y}, {actual.Z}), distance {error} > {tolerance}"));
    }
}
