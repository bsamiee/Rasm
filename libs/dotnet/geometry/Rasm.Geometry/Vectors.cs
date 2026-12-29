using System.Numerics;

namespace Rasm.Geometry;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Vectors {
    internal static double Determinant2(double a, double b, double c, double d) {
        double forward = a * b;
        double reverse = c * d;
        return double.IsFinite(forward) && double.IsFinite(reverse)
            ? forward - reverse + (double.FusedMultiplyAdd(a, b, -forward) - double.FusedMultiplyAdd(c, d, -reverse))
            : forward - reverse;
    }

    internal static Fin<Unit> Fill<TResult>(ReadOnlyMemory<Vector3D<double>> points, Memory<TResult> results, int bands,
        Action<ReadOnlySpan<Vector3D<double>>, Span<TResult>> kernel)
        => (Fault.Unless(points.Length == results.Length, GeometryReason.Count, (points.Length, results.Length)),
            Fault.Unless(bands >= 1, GeometryReason.OutOfRange, bands))
            .Apply((_, _) => {
                int partitions = int.Min(points.Length, bands);
                Parallel.For(0, partitions, band => {
                    int start = (int)((long)points.Length * band / partitions);
                    int count = (int)((long)points.Length * (band + 1) / partitions) - start;
                    kernel(points.Span.Slice(start, count), results.Span.Slice(start, count));
                });
                return unit;
            }).As();

    extension(Complex value) {
        public double Cross(Complex other) => Determinant2(value.Real, other.Imaginary, value.Imaginary, other.Real);

        public double Dot(Complex other) => Determinant2(value.Real, other.Real, -value.Imaginary, other.Imaginary);

        public Vector3D<double> Raised => new(value.Real, value.Imaginary, 0d);
    }

    extension(Vector3D<double> vector) {
        public Complex Planar => new(vector.X, vector.Y);

        internal bool IsFinite => double.IsFinite(vector.X) && double.IsFinite(vector.Y) && double.IsFinite(vector.Z);

        internal bool IsNonZero => vector.X is not 0d || vector.Y is not 0d || vector.Z is not 0d;

        internal double Extent => double.Abs(double.MaxMagnitude(vector.X, double.MaxMagnitude(vector.Y, vector.Z)));

        internal double Norm => vector.Dot(in vector) is var squared && double.IsNormal(squared)
            ? double.Sqrt(squared)
            : double.Hypot(double.Hypot(vector.X, vector.Y), vector.Z);

        internal Vector3D<double> Unit => (vector / vector.Extent).Normalize();

        internal Vector3D<double> Direction => vector.Norm is > 0d and < double.PositiveInfinity and var length ? vector / length : default;

        internal Vector3D<double> CrossExact(Vector3D<double> other)
            => new(
                Determinant2(vector.Y, other.Z, vector.Z, other.Y),
                Determinant2(vector.Z, other.X, vector.X, other.Z),
                Determinant2(vector.X, other.Y, vector.Y, other.X));

        internal Vector3D<double> Lower(Vector3D<double> other) => new(double.Min(vector.X, other.X), double.Min(vector.Y, other.Y), double.Min(vector.Z, other.Z));

        internal Vector3D<double> Upper(Vector3D<double> other) => new(double.Max(vector.X, other.X), double.Max(vector.Y, other.Y), double.Max(vector.Z, other.Z));

        internal Vector3D<T> To<T>() where T : unmanaged, IFloatingPointIeee754<T>
            => new(T.CreateChecked(vector.X), T.CreateChecked(vector.Y), T.CreateChecked(vector.Z));
    }
}
