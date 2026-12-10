using MathNet.Numerics.LinearAlgebra;
using MathNet.Numerics.Statistics;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AffineMap {
    private AffineMap(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z, Vector3D<double> translation) => (X, Y, Z, Translation) = (x, y, z, translation);
    public Vector3D<double> X { get; }
    public Vector3D<double> Y { get; }
    public Vector3D<double> Z { get; }
    public Vector3D<double> Translation { get; }

    public AffineMap Inverse() => Of(Linear.Inverse(), new Vector3D<double>(0d, 0d, 0d)) switch { var inverse => new AffineMap(inverse.X, inverse.Y, inverse.Z, -inverse.Apply(Translation)) };

    private Matrix<double> Linear => Matrix<double>.Build.DenseOfColumnArrays([X.X, X.Y, X.Z], [Y.X, Y.Y, Y.Z], [Z.X, Z.Y, Z.Z]);

    public Vector3D<double> Apply(Vector3D<double> point) => (X * point.X) + (Y * point.Y) + (Z * point.Z) + Translation;

    public Fin<AffineMap> Then(AffineMap next) => Of(next.Linear * Linear, next.Apply(Translation)) switch { var composed => Validated(composed.X, composed.Y, composed.Z, composed.Translation) };

    public Option<double> UniformScale(double tolerance) =>
        Some(tolerance)
            .Filter(static amount => amount is >= 0d and < double.PositiveInfinity)
            .Map(_ => Linear.Svd(computeVectors: false))
            .Filter(svd => svd.ConditionNumber - 1d <= tolerance)
            .Map(static svd => svd.S.GeometricMean())
            .Filter(static scale => scale is > 0d and < double.PositiveInfinity);

    public static Fin<AffineMap> Validated(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z, Vector3D<double> translation) =>
        new AffineMap(x, y, z, translation) switch {
            var map => from finite in Fault.Unless(x.IsFinite && y.IsFinite && z.IsFinite && translation.IsFinite, GeometryRule.Range, map)
                       from regular in Fault.Unless(map.Linear.LU().U.Diagonal().All(static pivot => double.IsFinite(pivot) && pivot is not 0d)
                           && map.Inverse() is { X.IsFinite: true, Y.IsFinite: true, Z.IsFinite: true, Translation.IsFinite: true }, GeometryRule.Singular, map)
                       select map,
        };

    private static AffineMap Of(Matrix<double> linear, Vector3D<double> translation) =>
        new(new(linear[0, 0], linear[1, 0], linear[2, 0]), new(linear[0, 1], linear[1, 1], linear[2, 1]), new(linear[0, 2], linear[1, 2], linear[2, 2]), translation);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Vectors {
    extension(Vector3D<double> vector) {
        internal bool IsFinite => double.IsFinite(vector.X) && double.IsFinite(vector.Y) && double.IsFinite(vector.Z);

        internal bool IsNonZero => vector.X is not 0d || vector.Y is not 0d || vector.Z is not 0d;

        internal double Norm =>
            vector.IsFinite
                ? double.Max(double.Abs(vector.X), double.Max(double.Abs(vector.Y), double.Abs(vector.Z))) switch {
                    var scale when scale > 0d => scale * (vector / scale).Length(),
                    var scale => scale,
                }
                : vector.Length();

        internal Option<Vector3D<double>> Normalized() =>
            double.Max(double.Abs(vector.X), double.Max(double.Abs(vector.Y), double.Abs(vector.Z))) switch {
                var scale when vector.IsFinite && scale > 0d => (vector / scale) switch { var scaled => Some(scaled / scaled.Length()) },
                _ => None,
            };

        internal Vector3D<double> Each(Vector3D<double> other, Func<double, double, double> pick) => new(pick(vector.X, other.X), pick(vector.Y, other.Y), pick(vector.Z, other.Z));
    }
}
