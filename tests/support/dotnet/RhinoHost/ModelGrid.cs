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

    public static Gen<Vector3d> Offset { get; } = Point.Select(static point => new Vector3d(point));

    public static Gen<double> Size { get; } = Gen.Int[1_000, 50_000].Select(static units => units * Model.Absolute);

    public static Gen<double> Fraction { get; } = Gen.Int[0, 1000].Select(static step => step / 1000d);

    public static Gen<Vector3d> Direction { get; } = Gen.Frequency<Vector3d>(
        (1, Gen.OneOf(Vector3d.XAxis, -Vector3d.XAxis, Vector3d.YAxis, -Vector3d.YAxis, Vector3d.ZAxis, -Vector3d.ZAxis)),
        (7, Gen.Double.Unit.Select(Gen.Double.Unit, static (height, azimuth) => {
            double z = double.Lerp(-1d, 1d, height);
            double radius = double.Sqrt((1d - z) * (1d + z));
            (double sin, double cos) = double.SinCos(azimuth * double.Tau);
            return new Vector3d(radius * cos, radius * sin, z);
        })));

    public static Gen<(Vector3d Axis, double Angle)> Turn { get; } = Direction.Select(
        Gen.Frequency<double>(
            (1, Gen.OneOf(0d, double.Pi / 2d, -double.Pi / 2d, double.Pi, -double.Pi)),
            (7, Gen.Double.Unit.Select(static share => double.Lerp(-double.Pi, double.Pi, share)))),
        static (axis, angle) => (axis, angle));

    public static Gen<double> NearTolerance(double tolerance) => Gen.OneOf(0.5 * tolerance, tolerance, 2d * tolerance);

    public static Gen<Transform> Rotation { get; } = Turn.Select(static turn => Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin));

    public static Gen<Transform> Rigid { get; } = Offset.Select(Rotation, static (offset, rotation) => Transform.Translation(offset) * rotation);

    public static Gen<Plane> Frame { get; } = Point.Select(Rotation,
        static (origin, rotation) => new Plane(origin, rotation * Vector3d.XAxis, rotation * Vector3d.YAxis));

    public static Gen<Transform> Mirror { get; } = Point.Select(Direction, static (origin, normal) => Transform.Mirror(origin, normal));
#endif
}
