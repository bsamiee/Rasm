using System.Globalization;
using CsCheck;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GeometryPropertyTests {

    // --- [GENERATORS]

    private static readonly Gen<double> s_coord = Gen.Double[-50d, 50d];
    private static readonly Gen<Vector3D<double>> s_point = s_coord.Select(s_coord, s_coord, static (x, y, z) => new Vector3D<double>(x, y, z));
    private static readonly Gen<double> s_unitParam = Gen.Double[0d, 1d];
    private static readonly Gen<AffineMap> s_rigidScaledMap =
        Gen.Double[-double.Pi, double.Pi].Select(Gen.Double[0.25d, 4d], Gen.Bool, s_point, static (angle, scale, flip, shift) => {
            (double sin, double cos) = double.SinCos(angle);
            double sign = flip ? -1d : 1d;
            return AffineMap.Validated(
                new(scale * cos, scale * sin, 0d),
                new(-scale * sin, scale * cos, 0d),
                new(0d, 0d, sign * scale),
                shift).ThrowIfFail();
        });
    private static readonly Gen<Bounds> s_randomBounds =
        s_point.Select(Gen.Double[0.1d, 20d], Gen.Double[0.1d, 20d], Gen.Double[0.1d, 20d],
            static (min, dx, dy, dz) => Bounds.Validated(min, min + new Vector3D<double>(dx, dy, dz)).ThrowIfFail());

    // --- [AFFINE_GROUP]

    [Fact]
    public void AffineMapSatisfiesGroupInverseAndAssociativityLaws() =>
        s_rigidScaledMap.Select(s_rigidScaledMap, s_rigidScaledMap, s_point).Sample(static (a, b, c, p) => {
            AffineMap aInv = a.Inverse();
            TransformsTests.Close(p, aInv.Apply(a.Apply(p)), 1e-8, "left inverse");
            TransformsTests.Close(p, a.Apply(aInv.Apply(p)), 1e-8, "right inverse");

            AffineMap ab = a.Then(b).ThrowIfFail();
            AffineMap bc = b.Then(c).ThrowIfFail();
            AffineMap abThenC = ab.Then(c).ThrowIfFail();
            AffineMap aThenBc = a.Then(bc).ThrowIfFail();
            TransformsTests.Close(abThenC.Apply(p), aThenBc.Apply(p), 1e-6, "associativity");
            TransformsTests.Close(b.Apply(a.Apply(p)), ab.Apply(p), 1e-7, "composition action");
        });

    // --- [BOUNDS_LATTICE]

    [Fact]
    public void BoundsUnionAndIntersectionSatisfyCommutativeAssociativeIdempotentAndAbsorptionLaws() =>
        s_randomBounds.Select(s_randomBounds, s_randomBounds).Sample(static (a, b, c) => {
            Assert.Equal(a, a.Union(a));
            Assert.Equal(a.Union(b), b.Union(a));
            Assert.Equal(a.Union(b).Union(c), a.Union(b.Union(c)));
            Assert.Equal(Some(a), a.Intersection(a));
            Assert.Equal(a.Intersection(b), b.Intersection(a));
            Assert.Equal(Some(a), a.Intersection(a.Union(b)));
            Assert.Equal(a, a.Intersection(b).Match(Some: inter => a.Union(inter), None: () => a));
        });

    // --- [SCALAR_FIELDS]

    [Fact]
    public void ExactPrimitiveFieldsSatisfyOneLipschitzInequalityAndBlendEnvelope() =>
        s_point.Select(s_point, Gen.Double[0.5d, 10d], Gen.Double[0.2d, 5d], s_randomBounds).Sample(static (p, q, radius, blendRadius, boxBounds) => {
            ScalarField.Ball ball = ScalarField.Ball.Validated(new(1d, -2d, 3d), radius).ThrowIfFail();
            ScalarField.Box box = new(boxBounds);
            ScalarField.HalfSpace half = ScalarField.HalfSpace.Validated(new(0d, 1d, -1d), new(1d, 2d, -2d)).ThrowIfFail();
            ScalarField.Blend blend = ScalarField.Blend.Validated(ball, box, blendRadius).ThrowIfFail();

            double separation = (p - q).Length() + 1e-9;
            foreach (ScalarField field in Seq<ScalarField>(ball, box, half, new ScalarField.Combined([ball, box], Combination.Union), new ScalarField.Combined([ball, box], Combination.Intersection))) {
                double diff = double.Abs(field.Distance(p) - field.Distance(q));
                if (diff > separation)
                    throw FailException.ForFailure(string.Create(CultureInfo.InvariantCulture, $"1-Lipschitz violated for {field.GetType().Name}: |d(p)-d(q)|={diff} > |p-q|={separation}"));
            }

            double minAb = double.Min(ball.Distance(p), box.Distance(p));
            double blended = blend.Distance(p);
            Assert.True(blended <= minAb + 1e-11 && blended >= minAb - (blendRadius / 4d) - 1e-11,
                string.Create(CultureInfo.InvariantCulture, $"blend envelope violated: {blended} not in [{minAb - (blendRadius / 4d)}, {minAb}]"));
        });

    // --- [BEZIER_INVARIANTS]

    [Fact]
    public void BezierVolumeIsAffineInvariantAndPartitionOfUnityHolds() =>
        s_rigidScaledMap.Select(s_unitParam, s_unitParam, s_unitParam, s_point.Array[8, 8]).Sample(static (map, u, v, w, rawControls) => {
            Seq<Vector3D<double>> controls = toSeq(rawControls);
            BezierVolume volume = BezierVolume.Validated(1, 1, 1, controls).ThrowIfFail();
            BezierVolume mappedVolume = BezierVolume.Validated(1, 1, 1, controls.Map(map.Apply)).ThrowIfFail();
            Vector3D<double> uvw = new(u, v, w);

            TransformsTests.Close(map.Apply(volume.At(uvw)), mappedVolume.At(uvw), 1e-7, "BezierVolume affine invariance");

            Vector3D<double> constant = rawControls[0];
            BezierVolume constantVolume = BezierVolume.Validated(1, 1, 1, toSeq(Enumerable.Repeat(constant, 8))).ThrowIfFail();
            TransformsTests.Close(constant, constantVolume.At(uvw), 1e-10, "BezierVolume partition of unity");
        });

    [Fact]
    public void PolynomialPatchBernsteinNetMatchesPowerBasisForRandomQuadraticPatches() =>
        Gen.Double[-5d, 5d].Array[9, 9].Select(Gen.Double[-2d, 1d], Gen.Double[0.2d, 3d], s_unitParam, s_unitParam).Sample(static (coeffs, start, length, su, sv) => {
            Matrix<double> m = Matrix<double>.Build.Dense(3, 3, (r, c) => coeffs[(r * 3) + c]);
            Matrix<double> ones = Matrix<double>.Build.Dense(3, 3, 1d);
            ParameterSpan span = ParameterSpan.Validated(start, start + length).ThrowIfFail();
            PolynomialPatch patch = new(HomogeneousGrid.Validated(m, ones, ones, ones).ThrowIfFail(), span, span);
            HomogeneousGrid net = patch.Net;

            double u = span.Start + (su * span.Length);
            double v = span.Start + (sv * span.Length);
            double powerVal = 0d;
            double bernsteinVal = 0d;
            for (int i = 0; i <= 2; i++) {
                double bu = SpecialFunctions.Binomial(2, i) * double.Pow(su, i) * double.Pow(1d - su, 2 - i);
                for (int j = 0; j <= 2; j++) {
                    double bv = SpecialFunctions.Binomial(2, j) * double.Pow(sv, j) * double.Pow(1d - sv, 2 - j);
                    powerVal += m[i, j] * double.Pow(u, i) * double.Pow(v, j);
                    bernsteinVal += net.X[i, j] * bu * bv;
                }
            }

            Assert.Equal(powerVal, bernsteinVal, 1e-8);
        });
}
