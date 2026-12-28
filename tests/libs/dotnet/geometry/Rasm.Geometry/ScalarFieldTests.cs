using System.Collections.Generic;
using CsCheck;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ScalarFieldTests {
    private static ScalarField.Combined Without(ScalarField body, ScalarField cutter)
        => ScalarField.Combined.Validated([body, new ScalarField.Complement(cutter)], Combination.Intersection).ThrowIfFail();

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
            ScalarField.Implicit plane = new(p => (3d * p.X - 4d * p.Z - 6d) * factor);

            Assert.Equal(5d * steps, plane.Distance(new(2 + 3 * steps, 7, -4 * steps)), 1e-10);
        });

    [Fact]
    public void AnOverflowingDisplacementParallelToAPlaneDoesNotChangeItsSignedDistance() {
        ScalarField.HalfSpace plane = ScalarField.HalfSpace.Validated(new(-double.MaxValue, 2d, 0d), new(0d, 1d, 0d)).ThrowIfFail();

        Assert.Equal(3d, plane.Distance(new(double.MaxValue, 5d, 0d)));
    }

    // --- [COMBINATIONS]

    [Fact]
    public void AUnionFindsTheDeepestContainingSolidEvenWithAnUnboundedOperand()
        => Gen.Int[1, 40].Array[2, 24].Select(Gen.Int[-25, 25]).Sample(static (radii, x) => {
            ScalarField plane = ScalarField.HalfSpace.Validated(new(7, 0, 0), new(1e200, 0, 0)).ThrowIfFail();
            Seq<ScalarField> balls = toSeq(radii).Map(static ScalarField (radius, index) => ScalarField.Sphere.Validated(new(index, 0, 0), radius).ThrowIfFail());
            ScalarField solid = ScalarField.Combined.Validated(plane.Cons(balls), Combination.Union).ThrowIfFail();
            int nearest = radii.Select((radius, index) => int.Abs(index - x) - radius).Append(x - 7).Min();

            Assert.Equal(nearest, solid.Distance(new(x, 0, 0)), 1e-12);
        });

    [Fact]
    public void AUnionPrunesTheRemoteFieldsWhenBothCoordinateSpansOverflow() {
        const double Limit = double.MaxValue;
        Vector3D<double> nearest = new(0.25d * Limit, 0.10d * Limit, 0d);
        Seq<Vector3D<double>> sites = [new(-0.20d * Limit, 0.95d * Limit, 0d), new(-0.40d * Limit, -0.95d * Limit, 0d),
            nearest, new(0.75d * Limit, 0.85d * Limit, 0d)];
        List<Vector3D<double>> sampled = [];
        ScalarField union = ScalarField.Combined.Validated(sites.Map(ScalarField (site) => new ScalarField.Function(point => {
            sampled.Add(site);
            return double.Hypot(double.Hypot(point.X - site.X, point.Y - site.Y), point.Z - site.Z);
        }, Some(Bounds.Validated(site, site).ThrowIfFail()), MinimumSlope: 1d)), Combination.Union).ThrowIfFail();

        _ = union.Distance(default);

        Assert.Equal(nearest, Assert.Single(sampled));
    }

    [Fact]
    public void AConcentricCavityLeavesTheCuttersInteriorOutsideTheBody()
        => Gen.Double[0d, 4d].Sample(static x => {
            ScalarField body = ScalarField.Sphere.Validated(default, 10).ThrowIfFail();
            ScalarField cutter = ScalarField.Sphere.Validated(default, 3).ThrowIfFail();

            Assert.Equal(3d - x, Without(body, cutter).Distance(new(x, 0, 0)), 1e-12);
        });

    [Fact]
    public void AUnionOfBoredSpheresStillSkipsTheOnesFartherAwayThanItsNearest() {
        int sampled = 0;
        Seq<ScalarField> bored = toSeq(Enumerable.Range(0, 64)).Map<ScalarField>(at => {
            Vector3D<double> center = new(10d * at, 0d, 0d);
            Bounds extent = Bounds.Validated(center - new Vector3D<double>(1d, 1d, 1d), center + new Vector3D<double>(1d, 1d, 1d)).ThrowIfFail();
            ScalarField body = new ScalarField.Function(point => {
                sampled++;
                return (point - center).Length() - 1d;
            }, Some(extent), MinimumSlope: 1d);
            return Without(body, ScalarField.Sphere.Validated(center, 0.5d).ThrowIfFail());
        }).Strict();
        ScalarField row = ScalarField.Combined.Validated(bored, Combination.Union).ThrowIfFail();

        Assert.Equal(1d, row.Distance(new(100d, 2d, 0d)), 1e-12);
        Assert.InRange(sampled, 1, 3);
    }

    [Fact]
    public void ARepeatedCellMeasuresTheSameAsItsNearestCopy()
        => Gen.Double[-40d, 40d].Select(Gen.Double[-40d, 40d]).Sample(static (x, z) => {
            Vector3D<double> center = new(1d, 0d, -0.5d);
            ScalarField screen = ScalarField.Repeated.Validated(ScalarField.Sphere.Validated(center, 1d).ThrowIfFail(), new(5d, 0d, 4d)).ThrowIfFail();
            double nearest = Enumerable.Range(-12, 25).SelectMany(_ => Enumerable.Range(-12, 25), (across, up) =>
                double.Hypot(x - (center.X + 5d * across), z - (center.Z + 4d * up)) - 1d).Min();

            Assert.Equal(nearest, screen.Distance(new(x, 0d, z)), 1e-10);
        });

    // --- [BOUNDS]

    [Fact]
    public void AScaledShellIncludesItsOuterSkinOnBothSidesOfTheTranslatedCenter()
        => Gen.Int[1, 10].Select(Gen.Int[1, 6], Gen.Int[2, 8]).Sample(static (radius, halfThickness, scale) => {
            ScalarField.Shell shell = new(ScalarField.Sphere.Validated(default, radius).ThrowIfFail(), new ScalarField.Constant(2 * halfThickness));
            AffineMap map = AffineMap.Validated(new(0, -scale, 0), new(-scale, 0, 0), new(0, 0, scale), new(13, 5, -7)).ThrowIfFail();
            ScalarField placed = ScalarField.Transformed.Validated(shell, map, 1e-9).ThrowIfFail();
            Bounds bounds = placed.BoundsAt().ToFin().ThrowIfFail();
            double outer = (double)scale * (radius + halfThickness);

            Assert.Equal(13d - outer, bounds.Min.X, 1e-10);
            Assert.Equal(13d + outer, bounds.Max.X, 1e-10);
        });

    [Fact]
    public void TheBoundsOfBlendedCoincidentSpheresReachTheirNewZeroSurface()
        => Gen.Int[1, 20].Select(Gen.Int[1, 20]).Sample(static (radius, width) => {
            ScalarField ball = ScalarField.Sphere.Validated(default, radius).ThrowIfFail();
            ScalarField blend = ScalarField.Combined.Validated([ball, ball], Combination.Union, width).ThrowIfFail();

            Assert.Equal(radius + width / 4d, blend.BoundsAt().ToFin().ThrowIfFail().Max.Z);
        });

    [Fact]
    public void AnIntersectionWithAHalfSpaceRetainsTheFiniteClipButAUnionDoesNot() {
        Bounds extent = Bounds.Validated(new(-1, -2, -3), new(4, 5, 6)).ThrowIfFail();
        Seq<ScalarField> operands = [new ScalarField.Box(extent), ScalarField.HalfSpace.Validated(new(0d, 0d, 6d), new(0, 0, 1)).ThrowIfFail()];

        Assert.Equal(Some(extent), ScalarField.Combined.Validated(operands, Combination.Intersection).ThrowIfFail().BoundsAt());
        Assert.True(ScalarField.Combined.Validated(operands, Combination.Union).ThrowIfFail().BoundsAt().IsNone);
    }
}
