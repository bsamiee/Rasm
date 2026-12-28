using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LawTests {
    [Fact]
    public void LocalTwistAndScaleLeaveTheTargetOffsetUntwisted()
        => ModelGrid.Point.Select(ModelGrid.Fraction).Sample(static (local, t) => {
            Plane basis = new(new Point3d(1, 2, 3), Vector3d.YAxis, Vector3d.ZAxis);
            Plane target = new(new Point3d(10, -4, 6), Vector3d.ZAxis, Vector3d.XAxis);
            LawPlacement placement = new() {
                Twist = (0d, double.Tau),
                Scale = (1d, 5d),
                OffsetX = (1d, 9d),
                OffsetY = (-1d, -5d),
            };
            (double sin, double cos) = double.SinCos(double.Tau * t);
            double scale = 1d + 4d * t;
            Point3d expected = target.PointAt(1d + 8d * t + scale * (local.X * cos - local.Y * sin),
                -1d - 4d * t + scale * (local.X * sin + local.Y * cos), local.Z);

            RhinoHost.PointsClose(expected, placement.At(basis, target, t) * basis.PointAt(local.X, local.Y, local.Z), ModelGrid.Model.Absolute);
        });
}
