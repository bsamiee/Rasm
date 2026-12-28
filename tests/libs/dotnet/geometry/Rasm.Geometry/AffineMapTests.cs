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

    [Fact]
    public void ACollapsedAxisCannotDefineAPlacement()
        => Expect.FailedReason(AffineMap.Validated(new(0, 0, 0), new(0, 1, 0), new(0, 0, 1), default), GeometryReason.Singular);

    // --- [DISTANCES]

    [Fact]
    public void EqualAxisLengthsCannotHideShearFromADistanceField() {
        AffineMap skew = AffineMap.Validated(new(5, 0, 0), new(3, 4, 0), new(0, 0, 5), default).ThrowIfFail();
        ScalarField ball = ScalarField.Sphere.Validated(default, 1d).ThrowIfFail();

        Expect.FailedReason(ScalarField.Transformed.Validated(ball, skew, 0.01d), GeometryReason.Distorted);
    }
}
