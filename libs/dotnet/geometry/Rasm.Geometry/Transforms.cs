using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AffineMap {
    private static readonly double s_flatVolume = 32d * Precision.DoublePrecision;
    private AffineMap(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z, Vector3D<double> translation) => (X, Y, Z, Translation) = (x, y, z, translation);
    public Vector3D<double> X { get; }
    public Vector3D<double> Y { get; }
    public Vector3D<double> Z { get; }
    public Vector3D<double> Translation { get; }

    private (Vector3D<double> X, Vector3D<double> Y, Vector3D<double> Z, Vector3D<double> Translation) Reverse { get; init; }

    public AffineMap Inverse() => new(Reverse.X, Reverse.Y, Reverse.Z, Reverse.Translation) { Reverse = (X, Y, Z, Translation) };

    public Vector3D<double> Apply(Vector3D<double> point) => Project(point) + Translation;

    public Fin<AffineMap> Then(AffineMap next) => Validated(next.Project(X), next.Project(Y), next.Project(Z), next.Apply(Translation));

    public Option<double> UniformScale(double tolerance)
        => from stretch in Some(Stretch)
           where double.IsFinite(tolerance) && stretch.Greatest / stretch.Least - 1d <= tolerance && stretch.Mean is > 0d and < double.PositiveInfinity
           select stretch.Mean;

    internal (double Least, double Mean, double Greatest) Stretch {
        get {
            double extent = double.Max(X.Extent, double.Max(Y.Extent, Z.Extent));
            (Vector3D<double> x, Vector3D<double> y, Vector3D<double> z) = (X / extent, Y / extent, Z / extent);
            (double xy, double xz, double yz) = (x.Dot(in y), x.Dot(in z), y.Dot(in z));
            double mean = (x.LengthSquared() + y.LengthSquared() + z.LengthSquared()) / 3d;
            Vector3D<double> diagonal = new(x.LengthSquared() - mean, y.LengthSquared() - mean, z.LengthSquared() - mean);
            double largest = double.Max(diagonal.Extent, double.Max(double.Abs(xy), double.Max(double.Abs(xz), double.Abs(yz))));
            (Vector3D<double> first, Vector3D<double> second, Vector3D<double> third) =
                (new Vector3D<double>(diagonal.X, xy, xz) / largest, new Vector3D<double>(xy, diagonal.Y, yz) / largest, new Vector3D<double>(xz, yz, diagonal.Z) / largest);
            double shape = double.Sqrt((first.LengthSquared() + second.LengthSquared() + third.LengthSquared()) / 6d);
            (double spread, double turn) = largest switch {
                > 0d => (largest * shape, double.Acos(double.Clamp((first / shape).Dot((second / shape).Cross(third / shape)) / 2d, -1d, 1d)) / 3d),
                _ => (0d, 0d),
            };
            return (
                extent * double.Sqrt(mean + 2d * spread * double.Cos(turn + double.Tau / 3d)),
                extent * double.Cbrt(double.Abs(x.Dot(y.Cross(in z)))),
                extent * double.Sqrt(mean + 2d * spread * double.Cos(turn)));
        }
    }

    [MethodShape]
    public static Fin<AffineMap> Validated(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z, Vector3D<double> translation) {
        (Vector3D<double> alongX, Vector3D<double> alongY, Vector3D<double> alongZ) = (x / x.Extent, y / y.Extent, z / z.Extent);
        Vector3D<double> across = alongY.Cross(in alongZ);
        double volume = alongX.Dot(in across);
        (Vector3D<double> first, Vector3D<double> second, Vector3D<double> third) = (across / volume / x.Extent, alongZ.Cross(in alongX) / volume / y.Extent, alongX.Cross(in alongY) / volume / z.Extent);
        (Vector3D<double> u, Vector3D<double> v, Vector3D<double> w) = (new(first.X, second.X, third.X), new(first.Y, second.Y, third.Y), new(first.Z, second.Z, third.Z));
        Vector3D<double> offset = -(u * translation.X + v * translation.Y + w * translation.Z);
        return from finite in Fault.Unless(x.IsFinite && y.IsFinite && z.IsFinite && translation.IsFinite, GeometryReason.Range, (x, y, z, translation))
               from regular in Fault.Unless(double.Abs(volume) > s_flatVolume && u.IsFinite && v.IsFinite && w.IsFinite && offset.IsFinite, GeometryReason.Singular, (x, y, z, translation))
               select new AffineMap(x, y, z, translation) { Reverse = (u, v, w, offset) };
    }

    private Vector3D<double> Project(Vector3D<double> vector) => X * vector.X + Y * vector.Y + Z * vector.Z;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Spans {
    extension<T>(ReadOnlySpan<T> items) {
        internal TResult Reduced<TState, TResult>(TState state, TResult neutral, Func<TState, T, TResult> read, Func<TResult, TResult, TResult> join)
            => items.Length switch {
                0 => neutral,
                1 => read(state, items[0]),
                int count => join(items[..(count / 2)].Reduced(state, neutral, read, join), items[(count / 2)..].Reduced(state, neutral, read, join)),
            };
    }
}

internal static class Complexes {
    extension(Complex value) {
        internal double Cross(Complex other) => (Complex.Conjugate(value) * other).Imaginary;
    }
}

internal static class Vectors {
    extension(Vector3D<double> vector) {
        internal bool IsFinite => double.IsFinite(vector.X) && double.IsFinite(vector.Y) && double.IsFinite(vector.Z);

        internal bool IsNonZero => vector.X is not 0d || vector.Y is not 0d || vector.Z is not 0d;

        internal double Extent => double.Abs(double.MaxMagnitude(vector.X, double.MaxMagnitude(vector.Y, vector.Z)));

        internal double Norm
            => vector.LengthSquared() switch {
                > 1e-280 and <= double.MaxValue and var square => double.Sqrt(square),
                _ => vector.IsFinite && vector.IsNonZero ? vector.Extent * (vector / vector.Extent).Length() : vector.Length(),
            };

        internal Option<Vector3D<double>> Normalized() => vector.IsFinite && vector.IsNonZero ? (vector / vector.Extent).Normalize() : Option<Vector3D<double>>.None;

        internal Vector3D<double> Lower(Vector3D<double> other) => new(double.Min(vector.X, other.X), double.Min(vector.Y, other.Y), double.Min(vector.Z, other.Z));

        internal Vector3D<double> Upper(Vector3D<double> other) => new(double.Max(vector.X, other.X), double.Max(vector.Y, other.Y), double.Max(vector.Z, other.Z));
    }
}
