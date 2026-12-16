using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

public sealed class DecompositionTests {
    [Fact]
    public void DecompositionClassifiesEachAffineKindAndComposesBack()
        => s_classified.Sample(static (xform, kind) => {
            Decomposition parts = Decomposition.Of(xform, RhinoMath.ZeroTolerance).ThrowIfFail();
            Assert.IsType(kind, parts);
            Assert.InRange(Deviation(parts.Composed, xform), 0d, RhinoMath.SqrtEpsilon);
        });

    [Fact]
    public void ProjectiveTransformFailsAsUnsupported()
        => Gen.Int[0, 2].Select(Gen.OneOf(Gen.Double[0.01, 1d], Gen.Const(double.NaN), Gen.Const(double.PositiveInfinity), Gen.Const(double.Epsilon)))
            .Sample(static (column, weight) => Assert.Equal(
                RhinoReason.Unsupported,
                Decomposition.Of(new Transform(1d) { [3, column] = weight }, RhinoMath.ZeroTolerance).RequireFailure().Single<Fault<RhinoReason>>().Reason));

    [Fact]
    public void MirrorPairsInterpolateWithinTheMirroredOrientation()
        => ModelGrid.Mirror.Select(ModelGrid.Mirror).Sample(static (start, end) => {
            Decomposition first = Decomposition.Of(start, RhinoMath.ZeroTolerance).ThrowIfFail();
            Decomposition last = Decomposition.Of(end, RhinoMath.ZeroTolerance).ThrowIfFail();
            Func<double, Fin<Transform>> between = first.Toward(last).ThrowIfFail();
            Transform midpoint = between(0.5).ThrowIfFail();
            Assert.Equal(-1d, midpoint.Determinant, RhinoMath.SqrtEpsilon);
            Point3d point = new(3, -4, 7);
            RhinoHost.PointsClose(start * point, between(0d).ThrowIfFail() * point, RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(end * point, between(1d).ThrowIfFail() * point, RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(last.Toward(first).Bind(static at => at(0.5)).ThrowIfFail() * point, midpoint * point, RhinoMath.SqrtEpsilon);
        });

    [Fact]
    public void InterpolatingFromIdentityTowardsATurnTurnsByTheSameFraction()
        => ModelGrid.Turn.Select(ModelGrid.Fraction).Sample(static (turn, t) =>
            Assert.InRange(
                Deviation(
                    Decomposition.Of(Transform.Identity, RhinoMath.ZeroTolerance).ThrowIfFail()
                        .Toward(Decomposition.Of(Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin), RhinoMath.ZeroTolerance).ThrowIfFail()).Bind(at => at(t)).ThrowIfFail(),
                    Transform.Rotation(t * turn.Angle, turn.Axis, Point3d.Origin)),
                0d,
                RhinoMath.SqrtEpsilon));

    [Fact]
    public void HalfwayTowardsAHalfTurnIsAQuarterTurnAboutTheSameAxis() {
        Transform quarter = Decomposition.Of(Transform.Identity, RhinoMath.ZeroTolerance).ThrowIfFail()
            .Toward(Decomposition.Of(Transform.Rotation(Math.PI, Vector3d.ZAxis, Point3d.Origin), RhinoMath.ZeroTolerance).ThrowIfFail()).Bind(static at => at(0.5)).ThrowIfFail();
        Assert.Equal(0d, quarter.M00, RhinoMath.SqrtEpsilon);
        Assert.Equal(1d, Math.Abs(quarter.M10), RhinoMath.SqrtEpsilon);
        Assert.Equal(1d, quarter.M22, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public void InterpolatedTranslationIsTheLinearBlendOfItsEnds()
        => ModelGrid.Offset.Select(ModelGrid.Offset, ModelGrid.Fraction).Sample(static (start, end, t) =>
            Assert.InRange(
                Deviation(
                    Decomposition.Of(Transform.Translation(start), RhinoMath.ZeroTolerance).ThrowIfFail()
                        .Toward(Decomposition.Of(Transform.Translation(end), RhinoMath.ZeroTolerance).ThrowIfFail()).Bind(at => at(t)).ThrowIfFail(),
                    Transform.Translation(start + t * (end - start))),
                0d,
                RhinoMath.SqrtEpsilon));

    [Fact]
    public void ParameterBeyondEitherEndFailsAsOutOfRange()
        => Gen.OneOf(
                Gen.Double[-10d, -1e-6],
                Gen.Double[1d + 1e-6, 10d],
                Gen.OneOf(
                    Gen.Const(double.NaN),
                    Gen.Const(double.PositiveInfinity),
                    Gen.Const(double.NegativeInfinity),
                    Gen.Const(double.BitDecrement(0d)),
                    Gen.Const(double.BitIncrement(1d))))
            .Sample(static t =>
                Assert.Equal(
                    RhinoReason.OutOfRange,
                    Decomposition.Of(Transform.Identity, RhinoMath.ZeroTolerance).ThrowIfFail()
                        .Toward(Decomposition.Of(Transform.Identity, RhinoMath.ZeroTolerance).ThrowIfFail())
                        .Bind(at => at(t)).RequireFailure().Single<Fault<RhinoReason>>().Reason));

    [Fact]
    public void InterpolatingAMirrorTowardsARotationFailsAsMismatched()
        => ModelGrid.Mirror.Select(s_classified).Sample(static (mirror, rotated) =>
            Assert.Equal(
                RhinoReason.Mismatched,
                Decomposition.Of(mirror, RhinoMath.ZeroTolerance).ThrowIfFail()
                    .Toward(Decomposition.Of(rotated.Xform, RhinoMath.ZeroTolerance).ThrowIfFail())
                    .Bind(static at => at(0.5)).RequireFailure().Single<Fault<RhinoReason>>().Reason));

    [Fact]
    public void InterpolatingAPrincipalStretchMovesEveryAxisByItsOwnFraction()
        => s_factor.Select(s_factor, s_factor, ModelGrid.Fraction, ModelGrid.Point).Sample(static (x, y, z, t, point) => {
            Decomposition from = Decomposition.Of(Transform.Identity, RhinoMath.ZeroTolerance).ThrowIfFail();
            Decomposition to = Decomposition.Of(Transform.Scale(Plane.WorldXY, x, y, z), RhinoMath.ZeroTolerance).ThrowIfFail();
            Transform interpolated = from.Toward(to).Bind(at => at(t)).ThrowIfFail();
            Point3d expected = new(double.Lerp(point.X, x * point.X, t), double.Lerp(point.Y, y * point.Y, t), double.Lerp(point.Z, z * point.Z, t));
            RhinoHost.PointsClose(expected, (interpolated * point), ModelGrid.Model.Absolute);
        });


    private static readonly Gen<double> s_factor = Gen.Int[100, 10_000].Select(static units => units / 1000d);

    private static readonly Gen<Transform> s_stretch =
        from x in s_factor
        from y in s_factor
        from z in s_factor
        where Math.Abs(x - y) > 0.01 || Math.Abs(y - z) > 0.01
        select Transform.Scale(Plane.WorldXY, x, y, z);

    private static readonly Gen<(Transform Xform, Type Kind)> s_classified = Gen.OneOf(
        ModelGrid.Offset.Select(ModelGrid.Rotation, static (offset, turn) => (Transform.Translation(offset) * turn, typeof(Decomposition.Rigid))),
        ModelGrid.Offset.Select(ModelGrid.Rotation, s_factor.Where(static factor => Math.Abs(factor - 1d) > 0.01), static (offset, turn, factor) =>
            (Transform.Translation(offset) * turn * Transform.Scale(Point3d.Origin, factor), typeof(Decomposition.Similarity))),
        ModelGrid.Offset.Select(ModelGrid.Rotation, s_stretch, static (offset, turn, stretch) => (Transform.Translation(offset) * turn * stretch, typeof(Decomposition.Affine))),
        ModelGrid.Offset.Select(ModelGrid.Rotation, s_stretch, ModelGrid.Rotation, static (offset, turn, stretch, frame) =>
            (Transform.Translation(offset) * turn * stretch * frame, typeof(Decomposition.Affine))));

    [Fact]
    public void ACollapsedAxisCanBeReconstructedButCannotBeInterpolated() {
        Transform flatten = Transform.Translation(3d, 5d, 7d) * Transform.Scale(Plane.WorldXY, 2d, 0d, 4d);
        Decomposition collapsed = Decomposition.Of(flatten, RhinoMath.ZeroTolerance).ThrowIfFail();
        RhinoHost.PointsClose(new Point3d(1, 5, 19), collapsed.Composed * new Point3d(-1, 8, 3), RhinoMath.SqrtEpsilon);
        Decomposition rigid = Decomposition.Of(Transform.Identity, RhinoMath.ZeroTolerance).ThrowIfFail();
        _ = Expect.FailedReason(collapsed.Toward(rigid), RhinoReason.Unsupported);
    }

    private static double Deviation(Transform left, Transform right)
        => left.ToDoubleArray(true).Zip(right.ToDoubleArray(true), static (a, b) => double.Abs(a - b) / (1d + double.Abs(b))).Max();
}
