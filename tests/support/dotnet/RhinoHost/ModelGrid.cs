#if CSCHECK
using CsCheck;
#endif
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Host;

// --- [VALUES] --------------------------------------------------------------------------

public static class ModelGrid {
    public static Tolerances Model { get; } = Tolerances.Validated(RhinoMath.DefaultDistanceToleranceMillimeters, 0.01, RhinoMath.DefaultAngleTolerance).ThrowIfFail();

#if CSCHECK
    public static Gen<double> Coordinate { get; } = Steps(-100_000, 100_000);

    public static Gen<Point3d> Point { get; } = Coordinate.Select(Coordinate, Coordinate, static (x, y, z) => new Point3d(x, y, z));

    public static Gen<Vector3d> Offset { get; } = Point.Select(static point => new Vector3d(point));

    public static Gen<double> Size { get; } = Steps(1_000, 50_000);

    public static Gen<double> Fraction { get; } = Gen.Int[0, 1000].Select(static step => step / 1000d);

    public static Gen<Vector3d> Direction { get; } = Gen.Frequency(
        (1, Gen.OneOf(Vector3d.XAxis, -Vector3d.XAxis, Vector3d.YAxis, -Vector3d.YAxis, Vector3d.ZAxis, -Vector3d.ZAxis)),
        (7, Gen.Double.Unit.Select(Gen.Double.Unit, static (height, azimuth) => {
            double z = double.Lerp(-1d, 1d, height);
            double radius = double.Sqrt((1d - z) * (1d + z));
            (double sin, double cos) = double.SinCos(azimuth * double.Tau);
            return new Vector3d(radius * cos, radius * sin, z);
        })));

    private static readonly Gen<double> s_angle = Gen.Frequency(
        (1, Gen.OneOf(0d, double.Pi / 2d, -double.Pi / 2d, double.Pi)),
        (7, Gen.Double.Unit.Select(Gen.OneOf(1d, -1d), static (share, sign) => share * sign * double.Pi)));

    public static Gen<double> NearTolerance(double tolerance) => Gen.OneOf(0.5 * tolerance, tolerance, 2d * tolerance);

    public static Gen<Transform> Rigid { get; } = Offset.Select(Direction, s_angle,
        static (offset, axis, angle) => Transform.Translation(offset) * Transform.Rotation(angle, axis, Point3d.Origin));

    public static Gen<Plane> Frame { get; } = Point.Select(Direction, s_angle, static (origin, normal, angle) => {
        Plane basis = new(origin, normal);
        (double sin, double cos) = double.SinCos(angle);
        return new Plane(origin, cos * basis.XAxis + sin * basis.YAxis, cos * basis.YAxis - sin * basis.XAxis);
    });

    public static Gen<Transform> Mirror { get; } = Direction.Select(Coordinate,
        static (normal, distance) => Transform.Mirror(Point3d.Origin + distance * normal, normal));

    private static Gen<double> Steps(int minimum, int maximum) => Gen.Int[minimum, maximum].Select(static units => units * Model.Absolute);
#endif
}
