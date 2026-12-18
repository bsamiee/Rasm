#if CSCHECK
using CsCheck;
#endif
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Host;

public static class ModelGrid {
    public static Tolerances Model { get; } = Tolerances.Validated(RhinoMath.DefaultDistanceToleranceMillimeters, 0.01, RhinoMath.DefaultAngleTolerance).ThrowIfFail();

#if CSCHECK
    public static Gen<double> Coordinate { get; } = Gen.Int[-100_000, 100_000].Select(static units => units * Model.Absolute);

    public static Gen<Point3d> Point { get; } = Coordinate.Select(Coordinate, Coordinate, static (x, y, z) => new Point3d(x, y, z));

    public static Gen<Vector3d> Offset { get; } = Coordinate.Select(Coordinate, Coordinate, static (x, y, z) => new Vector3d(x, y, z));

    public static Gen<double> Size { get; } = Gen.Int[1_000, 50_000].Select(static units => units * Model.Absolute);

    public static Gen<double> Fraction { get; } = Gen.Int[0, 1000].Select(static step => step / 1000d);

    public static Gen<(Vector3d Axis, double Angle)> Turn { get; } =
        from x in Gen.Int[-1000, 1000]
        from y in Gen.Int[-1000, 1000]
        from z in Gen.Int[-1000, 1000]
        let axis = new Vector3d(x, y, z)
        where axis.Length > 100d
        from steps in Gen.Int[-179_999, 179_999]
        select (axis, steps * Model.Angle / 1000d);

    public static Gen<double> NearTolerance(double tolerance) => Gen.OneOf(0.5 * tolerance, tolerance, 2d * tolerance);

    public static Gen<Transform> Rotation { get; } = Turn.Select(static turn => Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin));

    public static Gen<Transform> Rigid { get; } = Offset.Select(Rotation, static (offset, rotation) => Transform.Translation(offset) * rotation);

    public static Gen<Plane> Frame { get; } = Rigid.Select(static pose => new Plane(pose * Point3d.Origin, pose * Vector3d.XAxis, pose * Vector3d.YAxis));

    public static Gen<Transform> Mirror { get; } =
        Point.Select(Offset.Where(static normal => normal.Length > 1d), static (origin, normal) => Transform.Mirror(new Plane(origin, normal)));
#endif
}
