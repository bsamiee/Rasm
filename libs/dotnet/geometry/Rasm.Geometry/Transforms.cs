using System.Numerics;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra.Double;
using MathNet.Numerics.Statistics;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AffineMap {
    private AffineMap(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z, Vector3D<double> translation) => (X, Y, Z, Translation) = (x, y, z, translation);
    public Vector3D<double> X { get; }
    public Vector3D<double> Y { get; }
    public Vector3D<double> Z { get; }
    public Vector3D<double> Translation { get; }

    private (Vector3D<double> X, Vector3D<double> Y, Vector3D<double> Z, Vector3D<double> Translation) Reverse { get; init; }

    public AffineMap Inverse() => new(Reverse.X, Reverse.Y, Reverse.Z, Reverse.Translation) { Reverse = (X, Y, Z, Translation) };

    public Vector3D<double> Apply(Vector3D<double> point) => Project(point) + Translation;

    public Fin<AffineMap> Then(AffineMap next) => Validated(next.Project(X), next.Project(Y), next.Project(Z), next.Apply(Translation));

    public Option<(double Minimum, double Mean, double Maximum)> Stretch(double tolerance) {
        double extent = double.Max(X.Extent, double.Max(Y.Extent, Z.Extent));
        MathNet.Numerics.LinearAlgebra.Vector<double> scales = Basis(X / extent, Y / extent, Z / extent).Svd(computeVectors: false).S;
        (double minimum, double maximum) = (scales.Minimum(), scales.Maximum());
        return double.IsFinite(tolerance) && minimum > 0d && maximum / minimum - 1d <= tolerance
            && (minimum * extent, extent * scales.GeometricMean(), maximum * extent)
                is ( > 0d and var low, > 0d and < double.PositiveInfinity and var mean, < double.PositiveInfinity and var high)
                ? Some((low, mean, high))
                : None;
    }

    [MethodShape]
    public static Fin<AffineMap> Validated(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z, Vector3D<double> translation) {
        Error Singular() => new GeometryError.Singular(x, y, z, translation);
        return from finite in guard<Error>(x.IsFinite && y.IsFinite && z.IsFinite && translation.IsFinite,
            () => new GeometryError.Range<(Vector3D<double>, Vector3D<double>, Vector3D<double>, Vector3D<double>)>((x, y, z, translation))).ToFin()
               let size = (X: x.Extent, Y: y.Extent, Z: z.Extent)
               from axes in guard<Error>(size is ( > 0d, > 0d, > 0d), Singular).ToFin()
               let factor = Basis(x / size.X, y / size.Y, z / size.Z).LU()
               from regular in guard<Error>(double.Abs(factor.Determinant) > 32d * Precision.DoublePrecision, Singular).ToFin()
               let inverse = factor.Inverse().EnumerateColumns().Select(column => new Vector3D<double>(column[0] / size.X, column[1] / size.Y, column[2] / size.Z)).ToArray()
               let offset = -(inverse[0] * translation.X + inverse[1] * translation.Y + inverse[2] * translation.Z)
               from representable in guard<Error>(inverse.All(static axis => axis.IsFinite) && offset.IsFinite, Singular).ToFin()
               select new AffineMap(x, y, z, translation) { Reverse = (inverse[0], inverse[1], inverse[2], offset) };
    }

    private static DenseMatrix Basis(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z) => DenseMatrix.OfColumnArrays([x.X, x.Y, x.Z], [y.X, y.Y, y.Z], [z.X, z.Y, z.Z]);

    private Vector3D<double> Project(Vector3D<double> vector) => X * vector.X + Y * vector.Y + Z * vector.Z;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Complexes {
    extension(Complex value) {
        internal double Cross(Complex other) {
            double forward = value.Real * other.Imaginary;
            double reverse = value.Imaginary * other.Real;
            return double.IsFinite(forward) && double.IsFinite(reverse)
                ? forward - reverse + (double.FusedMultiplyAdd(value.Real, other.Imaginary, -forward)
                    - double.FusedMultiplyAdd(value.Imaginary, other.Real, -reverse))
                : forward - reverse;
        }
    }
}

internal static class Vectors {
    extension(Vector3D<double> vector) {
        internal bool IsFinite => double.IsFinite(vector.X) && double.IsFinite(vector.Y) && double.IsFinite(vector.Z);

        internal bool IsNonZero => vector.X is not 0d || vector.Y is not 0d || vector.Z is not 0d;

        internal double Extent => double.Abs(double.MaxMagnitude(vector.X, double.MaxMagnitude(vector.Y, vector.Z)));

        internal double Norm => double.Hypot(double.Hypot(vector.X, vector.Y), vector.Z);

        internal Vector3D<double> Lower(Vector3D<double> other) => new(double.Min(vector.X, other.X), double.Min(vector.Y, other.Y), double.Min(vector.Z, other.Z));

        internal Vector3D<double> Upper(Vector3D<double> other) => new(double.Max(vector.X, other.X), double.Max(vector.Y, other.Y), double.Max(vector.Z, other.Z));
    }
}
