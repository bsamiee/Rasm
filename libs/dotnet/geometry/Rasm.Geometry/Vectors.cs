using System.Numerics;

namespace Rasm.Geometry;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Complexes {
    extension(Complex value) {
        internal double Cross(Complex other) => Vectors.Determinant2(value.Real, other.Imaginary, value.Imaginary, other.Real);

        internal double Dot(Complex other) => Vectors.Determinant2(value.Real, other.Real, -value.Imaginary, other.Imaginary);
    }
}

internal static class Vectors {
    internal static double Determinant2(double a, double b, double c, double d) {
        double forward = a * b;
        double reverse = c * d;
        return double.IsFinite(forward) && double.IsFinite(reverse)
            ? forward - reverse + (double.FusedMultiplyAdd(a, b, -forward) - double.FusedMultiplyAdd(c, d, -reverse))
            : forward - reverse;
    }

    extension(Vector3D<double> vector) {
        internal bool IsFinite => double.IsFinite(vector.X) && double.IsFinite(vector.Y) && double.IsFinite(vector.Z);

        internal bool IsNonZero => vector.X is not 0d || vector.Y is not 0d || vector.Z is not 0d;

        internal double Extent => double.Abs(double.MaxMagnitude(vector.X, double.MaxMagnitude(vector.Y, vector.Z)));

        internal double Norm => vector.Dot(in vector) is var squared && double.IsNormal(squared)
            ? double.Sqrt(squared)
            : double.Hypot(double.Hypot(vector.X, vector.Y), vector.Z);

        internal Vector3D<double> Unit => (vector / vector.Extent).Normalize();

        internal Vector3D<double> CrossExact(Vector3D<double> other)
            => new(
                Determinant2(vector.Y, other.Z, vector.Z, other.Y),
                Determinant2(vector.Z, other.X, vector.X, other.Z),
                Determinant2(vector.X, other.Y, vector.Y, other.X));

        internal Vector3D<double> Lower(Vector3D<double> other) => new(double.Min(vector.X, other.X), double.Min(vector.Y, other.Y), double.Min(vector.Z, other.Z));

        internal Vector3D<double> Upper(Vector3D<double> other) => new(double.Max(vector.X, other.X), double.Max(vector.Y, other.Y), double.Max(vector.Z, other.Z));
    }
}
