using CsCheck;
using Rasm.RhinoCommon.Document.Units;
using Rhino;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ModelGrid {

    // --- [TOLERANCES]

    public static Tolerances Model { get; } = Tolerances.Validated(RhinoMath.DefaultDistanceToleranceMillimeters, 0.01, RhinoMath.DefaultAngleTolerance).ThrowIfFail();

    // --- [GENERATORS]

    private static readonly Gen<Vector3d> s_direction =
        from x in Gen.Int[-1000, 1000]
        from y in Gen.Int[-1000, 1000]
        from z in Gen.Int[-1000, 1000]
        let axis = new Vector3d(x, y, z)
        where axis.Length > 100d
        select axis;

    public static Gen<double> Coordinate { get; } = Gen.Int[-100_000, 100_000].Select(static units => units * Model.Absolute);

    public static Gen<Point3d> Point { get; } = Coordinate.Select(Coordinate, Coordinate, static (x, y, z) => new Point3d(x, y, z));

    public static Gen<Vector3d> Offset { get; } = Coordinate.Select(Coordinate, Coordinate, static (x, y, z) => new Vector3d(x, y, z));

    public static Gen<double> Size { get; } = Gen.Int[1_000, 50_000].Select(static units => units * Model.Absolute);

    public static Gen<double> Fraction { get; } = Gen.Int[0, 1000].Select(static step => step / 1000d);

    public static Gen<(Vector3d Axis, double Angle)> Turn { get; } =
        s_direction.Select(Gen.Int[-179_999, 179_999], static (axis, steps) => (Axis: axis, Angle: steps * RhinoMath.DefaultAngleTolerance / 1000d));

    // --- [BOUNDARIES]

    public static Gen<double> NearTolerance(double tolerance) => Gen.OneOf(0.5 * tolerance, tolerance, 2d * tolerance);

    public static Gen<double> DegenerateSize { get; } = Gen.OneOf(0d, 0.5 * Model.Absolute, Model.Absolute);

    public static Gen<double> LargeCoordinate { get; } =
        Gen.Int[100_000, 10_000_000].Select(Gen.Bool, static (magnitude, negative) => negative ? -(double)magnitude : magnitude);

    public static Gen<(Vector3d First, Vector3d Second)> AntiparallelPair { get; } =
        s_direction.Select(Gen.OneOf(Gen.Const(1d), Gen.Int[1, 1000].Select(static units => units / 100d)), static (vector, scale) => (First: vector, Second: -vector * scale));

    public static Gen<(Point3d First, Point3d Second, Point3d Third)> CollinearTriple { get; } =
        from origin in Point
        from axis in s_direction
        from first in Size
        from second in Size
        let direction = axis / axis.Length
        select (First: origin, Second: origin + (direction * first), Third: origin + (direction * (first + second)));
}
