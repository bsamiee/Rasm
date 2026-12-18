using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LawTests {

    // --- [KEYS]

    [Fact]
    public void UnsortedMonotoneKeysInterpolateWithoutOvershootOrReversal()
        => Gen.Double[0.05d, 0.25d].Select(Gen.Double[0.65d, 0.95d], Gen.Int[2, 50], Gen.Int[51, 55], Gen.Bool)
            .Sample(static (early, late, low, high, increasing) => {
                double sign = increasing ? 1d : -1d;
                Law law = Law.Through.Validated([(late, sign * high), (0d, 0d), (1d, sign * 100d), (early, sign * low)]).ThrowIfFail();
                (double At, double Value)[] sorted = [(0d, 0d), (early, low), (late, high), (1d, 100d)];

                Assert.All(sorted.Zip(sorted.Skip(1)), interval => {
                    double[] values = [.. Enumerable.Range(0, 17).Select(step =>
                        sign * law.At(double.Lerp(interval.First.At, interval.Second.At, step / 16d)))];
                    Assert.Equal(interval.First.Value, values[0], RhinoMath.SqrtEpsilon);
                    Assert.Equal(interval.Second.Value, values[^1], RhinoMath.SqrtEpsilon);
                    Assert.All(values.Zip(values.Skip(1)), static pair => Assert.True(pair.Second >= pair.First - RhinoMath.SqrtEpsilon));
                });
            });

    [Fact]
    public void DuplicateKeysAloneCannotDefineAnInterpolation()
        => Gen.Double[0d, 1d].Sample(static at =>
            _ = Expect.FailedReason(Law.Through.Validated([(at, 1d), (at, 2d)]), RhinoReason.OutOfRange));

    [Theory]
    [InlineData(double.NaN, false)]
    [InlineData(double.PositiveInfinity, false)]
    [InlineData(double.NegativeInfinity, true)]
    [InlineData(double.NaN, true)]
    [InlineData(RhinoMath.UnsetValue, false)]
    [InlineData(RhinoMath.UnsetValue, true)]
    public void AnInvalidKeyReportsItsOriginalIndex(double invalid, bool ordinate) {
        Seq<(double At, double Value)> keys = [(1d, 2d), ordinate ? (0d, invalid) : (invalid, 0.5d), (0.5d, 1d)];

        Fault<RhinoReason> fault = Expect.FailedReason(Law.Through.Validated(keys), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(keys[1], Assert.IsType<(double, double)>(fault.Subject));
    }

    // --- [PLACEMENT]

    [Fact]
    public void LocalTwistAndScaleLeaveTheTargetOffsetUntwisted()
        => ModelGrid.Point.Select(ModelGrid.Fraction).Sample(static (local, t) => {
            Plane basis = new(new Point3d(1, 2, 3), Vector3d.YAxis, Vector3d.ZAxis);
            Plane target = new(new Point3d(10, -4, 6), Vector3d.ZAxis, Vector3d.XAxis);
            LawPlacement placement = new() {
                Twist = new Law.Linear(0d, double.Tau),
                Scale = new Law.Linear(1d, 5d),
                OffsetX = new Law.Linear(1d, 9d),
                OffsetY = new Law.Linear(-1d, -5d),
            };
            (double sin, double cos) = double.SinCos(double.Tau * t);
            double scale = 1d + 4d * t;
            Point3d expected = target.PointAt(1d + 8d * t + scale * (local.X * cos - local.Y * sin),
                -1d - 4d * t + scale * (local.X * sin + local.Y * cos), local.Z);

            RhinoHost.PointsClose(expected, placement.At(basis, target, t) * basis.PointAt(local.X, local.Y, local.Z), ModelGrid.Model.Absolute);
        });
}
