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

    private (Vector3D<double> X, Vector3D<double> Y, Vector3D<double> Z, Vector3D<double> Translation) Reverse { get; init; }

    public AffineMap Inverse() => new(Reverse.X, Reverse.Y, Reverse.Z, Reverse.Translation) { Reverse = (X, Y, Z, Translation) };

    public Vector3D<double> Apply(Vector3D<double> point) => Project(point) + Translation;

    public Fin<AffineMap> Then(AffineMap next) => Validated(next.Project(X), next.Project(Y), next.Project(Z), next.Apply(Translation));

    public Option<double> UniformScale(double tolerance)
        => Some(tolerance)
            .Filter(static amount => amount is >= 0d and < double.PositiveInfinity)
            .Map(_ => Linear(X, Y, Z).Svd(computeVectors: false))
            .Filter(svd => svd.ConditionNumber - 1d <= tolerance)
            .Map(static svd => svd.S.GeometricMean())
            .Filter(static scale => scale is > 0d and < double.PositiveInfinity);

    public static Fin<AffineMap> Validated(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z, Vector3D<double> translation)
        => from finite in Fault.Unless(x.IsFinite && y.IsFinite && z.IsFinite && translation.IsFinite, GeometryRule.Range, (x, y, z, translation))
           let factors = Linear(x, y, z).LU()
           from regular in Fault.Unless(factors.U.Diagonal().All(static pivot => double.IsFinite(pivot) && pivot is not 0d), GeometryRule.Singular, (x, y, z))
           let inverse = factors.Inverse()
           let u = new Vector3D<double>(inverse[0, 0], inverse[1, 0], inverse[2, 0])
           let v = new Vector3D<double>(inverse[0, 1], inverse[1, 1], inverse[2, 1])
           let w = new Vector3D<double>(inverse[0, 2], inverse[1, 2], inverse[2, 2])
           let offset = -((u * translation.X) + (v * translation.Y) + (w * translation.Z))
           from representable in Fault.Unless(u.IsFinite && v.IsFinite && w.IsFinite && offset.IsFinite, GeometryRule.Singular, (x, y, z, translation))
           select new AffineMap(x, y, z, translation) { Reverse = (u, v, w, offset) };

    private Vector3D<double> Project(Vector3D<double> vector) => (X * vector.X) + (Y * vector.Y) + (Z * vector.Z);

    private static Matrix<double> Linear(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z) => Matrix<double>.Build.Dense(3, 3, [x.X, x.Y, x.Z, y.X, y.Y, y.Z, z.X, z.Y, z.Z]);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Vectors {
    extension(Vector3D<double> vector) {
        internal bool IsFinite => double.IsFinite(vector.X) && double.IsFinite(vector.Y) && double.IsFinite(vector.Z);

        internal bool IsNonZero => vector.X is not 0d || vector.Y is not 0d || vector.Z is not 0d;

        internal double Norm
            => vector.IsFinite
                ? double.Max(double.Abs(vector.X), double.Max(double.Abs(vector.Y), double.Abs(vector.Z))) switch {
                    var scale when scale > 0d => scale * (vector / scale).Length(),
                    var scale => scale,
                }
                : vector.Length();

        internal Option<Vector3D<double>> Normalized()
            => double.Max(double.Abs(vector.X), double.Max(double.Abs(vector.Y), double.Abs(vector.Z))) switch {
                var scale when vector.IsFinite && scale > 0d => (vector / scale) switch { var scaled => Some(scaled / scaled.Length()) },
                _ => None,
            };

        internal Vector3D<double> Each(Vector3D<double> other, Func<double, double, double> pick) => new(pick(vector.X, other.X), pick(vector.Y, other.Y), pick(vector.Z, other.Z));
    }
}
