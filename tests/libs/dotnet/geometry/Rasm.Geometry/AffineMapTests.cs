using Rasm.Geometry.Fields;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AffineMapTests {

    // --- [INVERSION]

    [Fact]
    public void UndoingATranslationFollowedByAShearAndReflectionRestoresLocalCoordinates()
        => Gen.Int[-100, 100].Array[4].Sample(static coordinates => {
            (double x, double y, double z, double shear) = (coordinates[0], coordinates[1], coordinates[2], coordinates[3]);
            AffineMap shift = AffineMap.Validated(new(1, 0, 0), new(0, 1, 0), new(0, 0, 1), new(3, -7, 2)).ThrowIfFail();
            AffineMap basis = AffineMap.Validated(new(0, 2, 0), new(1, shear, 0), new(0, 0, 4), default).ThrowIfFail();
            Vector3D<double> world = new(y - 7, 2 * (x + 3) + shear * (y - 7), 4 * (z + 2));

            Vector3D<double> local = shift.Then(basis).ThrowIfFail().Inverse().Apply(world);

            Expect.Close(new Vector3D<double>(x, y, z), local, 1e-9, static (a, b) => (a - b).Length());
        });

    [Theory]
    [InlineData(0d, 0d)]
    [InlineData(1e-300, 1e100)]
    public void ACollapsedAxisOrOverflowingInverseCannotDefineAPlacement(double scale, double offset)
        => AffineMap.Validated(new(scale, 0, 0), new(0, 1, 0), new(0, 0, 1), new(offset, 0, 0)).RequireFailure().Single<GeometryReason.Singular>();

    [Fact]
    public void OverflowDuringCompositionIsReportedBeforeAPlacementCanBeUsed() {
        AffineMap magnify = AffineMap.Validated(new(1e200, 0, 0), new(0, 1, 0), new(0, 0, 1), default).ThrowIfFail();

        magnify.Then(magnify).RequireFailure().Single<GeometryReason.Range<(Vector3D<double>, Vector3D<double>, Vector3D<double>, Vector3D<double>)>>();
    }

    // --- [DISTANCES]

    [Theory]
    [InlineData(1e-120)]
    [InlineData(1e120)]
    public void ReflectionsPreserveUnsignedScaleEvenWhenTheVolumeCannotBeRepresented(double scale) {
        AffineMap map = AffineMap.Validated(new(scale, 0, 0), new(0, -scale, 0), new(0, 0, scale), default).ThrowIfFail();

        Assert.Equal(1d, map.Stretch(1e-9).ToFin().ThrowIfFail().Mean / scale, 1e-12);
    }

    [Fact]
    public void AFiniteMeanStretchCannotHideAnUnrepresentablePrincipalStretch() {
        const double Axis = 0.75d * double.MaxValue;
        AffineMap map = AffineMap.Validated(new(Axis, Axis / 2d, 0d), new(Axis / 2d, Axis, 0d), new(0d, 0d, Axis), default).ThrowIfFail();

        Assert.True(map.Stretch(3d).IsNone);
    }

    [Fact]
    public void EqualAxisLengthsCannotHideShearFromADistanceField() {
        AffineMap skew = AffineMap.Validated(new(5, 0, 0), new(3, 4, 0), new(0, 0, 5), default).ThrowIfFail();
        ScalarField ball = ScalarField.Ball.Validated(default, 1d).ThrowIfFail();

        ScalarField.Moved.Of(ball, skew, 0.01d).RequireFailure().Single<GeometryReason.Distortion>();
    }
}
