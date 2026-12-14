using System.Globalization;
using CsCheck;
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
            return AffineMap.Validated(
                new(scale * cos, scale * sin, 0d),
                new(-scale * sin, scale * cos, 0d),
                new(0d, 0d, flip ? -scale : scale),
                shift).ThrowIfFail();
        });
    private static readonly Gen<Bounds> s_randomBounds =
        s_point.Select(Gen.Double[0.1d, 20d], Gen.Double[0.1d, 20d], Gen.Double[0.1d, 20d],
            static (min, dx, dy, dz) => Bounds.Validated(min, min + new Vector3D<double>(dx, dy, dz)).ThrowIfFail());

    private static readonly Gen<AffineMap> s_placement =
        s_point.Select(s_point, Gen.Double[0.25d, 4d], Gen.Bool, s_point).Where(static (first, second, _, _, _) => first.Cross(in second).Length() > 1d).Select(static (first, second, scale, flip, shift) => {
            Vector3D<double> x = first / first.Length();
            Vector3D<double> z = first.Cross(in second) / first.Cross(in second).Length();
            return AffineMap.Validated(scale * x, scale * z.Cross(in x), (flip ? -scale : scale) * z, shift / 10d).ThrowIfFail();
        });
    private static readonly Gen<ScalarField> s_leaf = Gen.OneOf(
        s_point.Select(Gen.Double[0.5d, 4d], static (center, radius) => (ScalarField)ScalarField.Ball.Validated(center / 25d, radius).ThrowIfFail()),
        s_randomBounds.Select(static extent => (ScalarField)new ScalarField.Box(Bounds.Validated(extent.Min / 25d, extent.Min / 25d + (extent.Max - extent.Min) / 4d).ThrowIfFail())));
    private static readonly Gen<ScalarField> s_field = Gen.Recursive<ScalarField>(static (depth, inner) => depth is 3
        ? s_leaf
        : Gen.OneOf(
            s_leaf,
            inner.Select(s_placement, static (field, map) => (ScalarField)ScalarField.Moved.Of(field, map, 1e-6).ThrowIfFail()),
            inner.Select(Gen.Double[-0.5d, 2d], static (field, amount) => (ScalarField)new ScalarField.Offset(field, ScalarField.Uniform.Validated(amount).ThrowIfFail())),
            inner.Select(Gen.Double[0.1d, 2d], static (field, thickness) => (ScalarField)new ScalarField.Shell(field, ScalarField.Uniform.Validated(thickness).ThrowIfFail())),
            inner.Select(inner, static (body, cutter) => (ScalarField)new ScalarField.Difference(body, cutter)),
            inner.Select(inner, Gen.Double[0.1d, 4d], static (a, b, radius) => (ScalarField)ScalarField.Blend.Validated(a, b, radius).ThrowIfFail()),
            inner.Array[1, 4].Select(Gen.OneOf(Combination.Union, Combination.Intersection), static (operands, combination) => (ScalarField)new ScalarField.Combined(toSeq(operands), combination))));

    // --- [AFFINE_GROUP]

    [Fact]
    public void AffineMapSatisfiesGroupInverseAndAssociativityLaws()
        => s_rigidScaledMap.Select(s_rigidScaledMap, s_rigidScaledMap, s_point).Sample(static (a, b, c, p) => {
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

    [Fact]
    public void EveryAcceptedMapGivesPointsBackHoweverFlatItIs()
        => s_placement.Select(s_placement, Gen.Double[0d, 20d], s_point).Sample(static (turn, next, flatness, point) =>
            _ = turn.Then(AffineMap.Validated(new(1d, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, double.Pow(10d, -flatness)), default).ThrowIfFail()).Bind(flat => flat.Then(next)).Map(map => {
                double error = (map.Inverse().Apply(map.Apply(point)) - point).Length();
                Assert.True(error <= 100d, string.Create(CultureInfo.InvariantCulture, $"flattened by 1e-{flatness}: {point} comes back off by {error}"));
                return unit;
            }));

    // --- [BOUNDS_LATTICE]

    [Fact]
    public void BoundsUnionAndIntersectionSatisfyCommutativeAssociativeIdempotentAndAbsorptionLaws()
        => s_randomBounds.Select(s_randomBounds, s_randomBounds).Sample(static (a, b, c) => {
            Assert.Equal(a, a.Union(a));
            Assert.Equal(a.Union(b), b.Union(a));
            Assert.Equal(a.Union(b).Union(c), a.Union(b.Union(c)));
            Assert.Equal(Some(a), a.Intersection(a));
            Assert.Equal(a.Intersection(b), b.Intersection(a));
            Assert.Equal(Some(a), a.Intersection(a.Union(b)));
        });

    // --- [SCALAR_FIELDS]

    [Fact]
    public void ExactPrimitiveFieldsSatisfyOneLipschitzInequalityAndBlendEnvelope()
        => s_point.Select(s_point, Gen.Double[0.5d, 10d], Gen.Double[0.2d, 5d], s_randomBounds).Sample(static (p, q, radius, blendRadius, boxBounds) => {
            ScalarField.Ball ball = ScalarField.Ball.Validated(new(1d, -2d, 3d), radius).ThrowIfFail();
            ScalarField.Box box = new(boxBounds);
            ScalarField.HalfSpace half = ScalarField.HalfSpace.Validated(new(0d, 1d, -1d), new(1d, 2d, -2d)).ThrowIfFail();
            ScalarField.Blend blend = ScalarField.Blend.Validated(ball, box, blendRadius).ThrowIfFail();

            double separation = (p - q).Length() + 1e-9;
            Assert.All(
                Seq<ScalarField>(ball, box, half, new ScalarField.Combined([ball, box], Combination.Union), new ScalarField.Combined([ball, box], Combination.Intersection)),
                field => {
                    double diff = double.Abs(field.Distance(p) - field.Distance(q));
                    Assert.True(diff <= separation, string.Create(CultureInfo.InvariantCulture, $"1-Lipschitz violated for {field.GetType().Name}: |d(p)-d(q)|={diff} > |p-q|={separation}"));
                });

            double minAb = double.Min(ball.Distance(p), box.Distance(p));
            double blended = blend.Distance(p);
            Assert.True(blended <= minAb + 1e-11 && blended >= minAb - blendRadius / 4d - 1e-11,
                string.Create(CultureInfo.InvariantCulture, $"blend envelope violated: {blended} not in [{minAb - blendRadius / 4d}, {minAb}]"));
        });

    [Fact]
    public void BoundsHoldEveryPointOfAFieldUnderAnyCompositionAndPlacement()
        => s_field.Select(s_placement, s_point.Select(static point => point / 4d).Array[64]).Sample(static (field, map, points) => {
            ScalarField placed = ScalarField.Moved.Of(field, map, 1e-6).ThrowIfFail();
            Bounds bounds = placed.Bounds.IfNone(static () => throw FailException.ForFailure("expected bounds"));
            Assert.All(points.Where(point => placed.Distance(point) <= 0d), point =>
                Assert.True(bounds.Min.X - 1e-9 <= point.X && bounds.Min.Y - 1e-9 <= point.Y && bounds.Min.Z - 1e-9 <= point.Z && point.X <= bounds.Max.X + 1e-9 && point.Y <= bounds.Max.Y + 1e-9 && point.Z <= bounds.Max.Z + 1e-9,
                    $"{point} lies in {placed} and outside {bounds}"));
        });

    [Fact]
    public void UnionsMeasureTheirNearestOperandHoweverManyTheyHold()
        => s_field.Array[2, 24].Select(s_point).Sample(static (operands, point) =>
            Assert.Equal(operands.Min(operand => operand.Distance(point)), new ScalarField.Combined(toSeq(operands), Combination.Union).Distance(point), 1e-9));

    // --- [ANALYTIC_CURVES]

    [Fact]
    public void InsideRollsAreRefusedExactlyWhereTheirPointsLieOnOneLine()
        => Gen.Int[1, 6].Select(Gen.Int[1, 6], Gen.OneOf(0d, 0.5d, 1d, 1.75d)).Sample(static (@fixed, rolling, arm) => {
            double hub = @fixed / (double)rolling - 1d;
            ImmutableArray<(double X, double Y)> points = [.. Enumerable.Range(0, 61).Select(step => step * 0.7d).Select(turn => (hub * double.Cos(turn) + arm * double.Cos(hub * turn), hub * double.Sin(turn) - arm * double.Sin(hub * turn)))];
            double area = points.Zip(points.Skip(1), (left, right) => double.Abs((left.X - points[0].X) * (right.Y - points[0].Y) - (right.X - points[0].X) * (left.Y - points[0].Y))).Max();
            Assert.Equal(area > 1e-9, AnalyticCurve.Trochoid.Validated(new Roll.Circle(@fixed, rolling, RollSide.Inside), 1d, arm).IsSucc);
        });

    [Fact]
    public void EveryAcceptedCurveHasFinitePointsOverItsSpan() {
        Gen<double> number = Gen.Frequency((6, Gen.Double[-4d, 4d]), (1, Gen.OneOf(0d, double.NaN, double.PositiveInfinity, double.NegativeInfinity)));
        Gen.OneOf(
            number.Array[3].Select(static held => ParameterSpan.Validated(-2d, 3d).Bind(length => AnalyticCurve.Intrinsic.Validated(new(held), length)).Map(static AnalyticCurve (curve) => curve)),
            number.Array[5].Select(Gen.Int[0, 9], Gen.Int[0, 3], static (held, numerator, denominator) =>
                AnalyticCurve.Superformula.Validated((numerator, denominator), (held[0], held[1], held[2]), (held[3], held[4])).Map(static AnalyticCurve (curve) => curve)),
            number.Array[2].Select(Gen.Int[0, 6], Gen.Int[0, 6], Gen.OneOf(RollSide.Inside, RollSide.Outside), static (held, @fixed, rolling, side) =>
                AnalyticCurve.Trochoid.Validated(new Roll.Circle(@fixed, rolling, side), held[0], held[1]).Map(static AnalyticCurve (curve) => curve)),
            number.Array[6].Select(Gen.Int[-1, 5], static (held, frequency) =>
                AnalyticCurve.Harmonic.Validated([new(frequency, new(held[0], held[1], held[2]), new(held[3], held[4], held[5]))]).Map(static AnalyticCurve (curve) => curve)))
            .Select(s_unitParam)
            .Sample(static (made, along) => _ = made.Map(curve => {
                Vector3D<double> point = curve.At(curve.Joins[0] + along * (curve.Joins[^1] - curve.Joins[0]));
                Assert.True(double.IsFinite(point.X) && double.IsFinite(point.Y) && double.IsFinite(point.Z), $"{curve} gives {point}");
                return unit;
            }));
    }

    // --- [BEZIER_INVARIANTS]

    [Fact]
    public void BezierVolumeIsAffineInvariantAndPartitionOfUnityHolds()
        => s_rigidScaledMap.Select(s_unitParam, s_unitParam, s_unitParam, s_point.Array[8, 8]).Sample(static (map, u, v, w, rawControls) => {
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
    public void PolynomialPatchBernsteinNetMatchesPowerBasisForRandomQuadraticPatches()
        => Gen.Double[-5d, 5d].Array[9, 9].Select(Gen.Double[-2d, 1d], Gen.Double[0.2d, 3d], Gen.Double[-2d, 1d], Gen.Double[0.2d, 3d], s_unitParam, s_unitParam)
            .Sample(static (coeffs, uStart, uLength, vStart, vLength, su, sv) => {
                Matrix<double> m = Matrix<double>.Build.Dense(3, 3, (r, c) => coeffs[r * 3 + c]);
                Matrix<double> ones = Matrix<double>.Build.Dense(3, 3, 1d);
                ParameterSpan uSpan = ParameterSpan.Validated(uStart, uStart + uLength).ThrowIfFail();
                ParameterSpan vSpan = ParameterSpan.Validated(vStart, vStart + vLength).ThrowIfFail();
                HomogeneousGrid net = new PolynomialPatch(HomogeneousGrid.Validated(m, ones, ones, ones).ThrowIfFail(), uSpan, vSpan).Net;
                double u = uSpan.Start + su * uSpan.Length;
                double v = vSpan.Start + sv * vSpan.Length;
                Assert.Equal(BezierTests.EvalPower(m, u, v), BezierTests.EvalBernstein(net.X, su, sv), 1e-8);
            });
}
