using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FieldsTests {

    // --- [DISTANCES]

    [Theory]
    [InlineData(1e-200)]
    [InlineData(1e200)]
    public void ABoxCornerIsFiveUnitsFromAThreeByFourOffsetEvenWhenSquaringLosesTheScale(double unitSize) {
        ScalarField.Box box = new(Bounds.Validated(default, new(unitSize, unitSize, unitSize)).ThrowIfFail());

        Assert.Equal(5d, box.Distance(new(-3 * unitSize, -4 * unitSize, unitSize / 2)) / unitSize, 1e-12);
    }

    [Fact]
    public void RescalingAPlaneEquationCannotChangeSignedPerpendicularDistance()
        => Gen.Int[1, 100].Select(Gen.Int[-30, 30]).Sample(static (factor, steps) => {
            ScalarField.Level plane = new(p => (3d * p.X - 4d * p.Z - 6d) * factor);

            Assert.Equal(5d * steps, plane.Distance(new(2 + 3 * steps, 7, -4 * steps)), 1e-10);
        });

    [Fact]
    public void AUnionFindsTheDeepestContainingSolidEvenWithAnUnboundedOperand()
        => Gen.Int[1, 40].Array[2, 24].Select(Gen.Int[-25, 25]).Sample(static (radii, x) => {
            ScalarField plane = ScalarField.HalfSpace.Validated(new(7, 0, 0), new(1e200, 0, 0)).ThrowIfFail();
            Seq<ScalarField> balls = toSeq(radii).Map(static ScalarField (radius, index) => ScalarField.Ball.Validated(new(index, 0, 0), radius).ThrowIfFail());
            ScalarField.Combined solid = new(plane.Cons(balls), Combination.Union);
            int nearest = radii.Select((radius, index) => int.Abs(index - x) - radius).Append(x - 7).Min();

            Assert.Equal(nearest, solid.Distance(new(x, 0, 0)), 1e-12);
        });

    [Fact]
    public void AThroughHoleLeavesTheCuttersInteriorOutsideTheBody()
        => Gen.Double[0d, 4d].Sample(static x => {
            ScalarField body = ScalarField.Ball.Validated(default, 10).ThrowIfFail();
            ScalarField cutter = ScalarField.Ball.Validated(default, 3).ThrowIfFail();

            Assert.Equal(3d - x, new ScalarField.Difference(body, cutter).Distance(new(x, 0, 0)), 1e-12);
        });

    // --- [BOUNDS]

    [Fact]
    public void AScaledShellIncludesItsOuterSkinOnBothSidesOfTheTranslatedCenter()
        => Gen.Int[1, 10].Select(Gen.Int[1, 6], Gen.Int[2, 8]).Sample(static (radius, halfThickness, scale) => {
            ScalarField.Shell shell = new(ScalarField.Ball.Validated(default, radius).ThrowIfFail(), ScalarField.Uniform.Validated(2 * halfThickness).ThrowIfFail());
            AffineMap map = AffineMap.Validated(new(0, -scale, 0), new(-scale, 0, 0), new(0, 0, scale), new(13, 5, -7)).ThrowIfFail();
            ScalarField placed = ScalarField.Moved.Of(shell, map, 1e-9).ThrowIfFail();
            Bounds bounds = placed.Bounds.ToFin().ThrowIfFail();
            double outer = scale * (radius + halfThickness);

            Assert.Equal(13d - outer, bounds.Min.X, 1e-10);
            Assert.Equal(13d + outer, bounds.Max.X, 1e-10);
            Assert.Equal(-scale * halfThickness, placed.Distance(new(13, 5 + scale * radius, -7)), 1e-10);
        });

    [Fact]
    public void BlendingCoincidentSurfacesExtendsTheMeshBeyondBothOriginalBounds() {
        ScalarField ball = ScalarField.Ball.Validated(default, 2).ThrowIfFail();
        ScalarField blend = ScalarField.Blend.Validated(ball, ball, 4).ThrowIfFail();

        Assert.Equal(0d, blend.Distance(new(0, 0, 3)), 1e-12);
        Assert.True(blend.Bounds.ToFin().ThrowIfFail().Max.Z >= 3d);
    }

    [Fact]
    public void AnIntersectionWithAHalfSpaceRetainsTheFiniteClipButAUnionDoesNot() {
        Bounds extent = Bounds.Validated(new(-1, -2, -3), new(4, 5, 6)).ThrowIfFail();
        Seq<ScalarField> operands = [new ScalarField.Box(extent), ScalarField.HalfSpace.Validated(default, new(0, 0, 1)).ThrowIfFail()];

        Assert.Equal(Some(extent), new ScalarField.Combined(operands, Combination.Intersection).Bounds);
        Assert.True(new ScalarField.Combined(operands, Combination.Union).Bounds.IsNone);
    }
}
