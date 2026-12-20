using System.Numerics;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra.Double;
using MathNet.Numerics.Statistics;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AffineMap {
    private AffineMap(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z, Vector3D<double> translation, int orientation)
        => (X, Y, Z, Translation, Orientation) = (x, y, z, translation, orientation);

    public static AffineMap Identity { get; } = new(new(1d, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), default, 1) {
        Reverse = (new(1d, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), default),
    };

    public Vector3D<double> X { get; }
    public Vector3D<double> Y { get; }
    public Vector3D<double> Z { get; }
    public Vector3D<double> Translation { get; }
    public int Orientation { get; }

    public double Determinant => X.CrossExact(Y).Dot(Z);

    private (Vector3D<double> X, Vector3D<double> Y, Vector3D<double> Z, Vector3D<double> Translation) Reverse { get; init; }

    public AffineMap Inverse() => new(Reverse.X, Reverse.Y, Reverse.Z, Reverse.Translation, Orientation) { Reverse = (X, Y, Z, Translation) };

    public Vector3D<double> Apply(Vector3D<double> point) => ApplyVector(point) + Translation;

    public Vector3D<double> ApplyVector(Vector3D<double> vector) => X * vector.X + Y * vector.Y + Z * vector.Z;

    public Vector3D<double> ApplyNormal(Vector3D<double> normal) => new(Reverse.X.Dot(in normal), Reverse.Y.Dot(in normal), Reverse.Z.Dot(in normal));

    public Fin<AffineMap> Then(AffineMap next) => Validated(next.ApplyVector(X), next.ApplyVector(Y), next.ApplyVector(Z), next.Apply(Translation));

    public Option<(double Minimum, double Mean, double Maximum)> PrincipalStretches() {
        double extent = double.Max(X.Extent, double.Max(Y.Extent, Z.Extent));
        MathNet.Numerics.LinearAlgebra.Vector<double> scales = DenseMatrix.OfColumnArrays(
            [X.X / extent, X.Y / extent, X.Z / extent],
            [Y.X / extent, Y.Y / extent, Y.Z / extent],
            [Z.X / extent, Z.Y / extent, Z.Z / extent]).Svd(computeVectors: false).S;
        return (scales.Minimum() * extent, extent * scales.GeometricMean(), scales.Maximum() * extent) switch {
            ( > 0d and var low, > 0d and < double.PositiveInfinity and var mean, < double.PositiveInfinity and var high) => Some((low, mean, high)),
            _ => None,
        };
    }

    public Option<(double Minimum, double Mean, double Maximum)> Stretch(double tolerance)
        => double.IsFinite(tolerance) ? PrincipalStretches().Filter(stretch => stretch.Maximum / stretch.Minimum - 1d <= tolerance) : None;

    // --- [CONSTRUCTION]

    public static Fin<AffineMap> FromTranslation(Vector3D<double> offset)
        => guard<Error>(offset.IsFinite, () => new GeometryReason.Range<Vector3D<double>>(offset)).ToFin()
            .Map(_ => new AffineMap(new(1d, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), offset, 1) {
                Reverse = (new(1d, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), -offset),
            });

    public static Fin<AffineMap> FromScale(Vector3D<double> factors)
        => Validated(new(factors.X, 0d, 0d), new(0d, factors.Y, 0d), new(0d, 0d, factors.Z), default);

    public static Fin<AffineMap> FromRotation(Vector3D<double> axis, double angle)
        => (guard<Error>(axis.IsFinite && axis.IsNonZero, () => new GeometryReason.Degenerate<Vector3D<double>>(axis)).ToFin(),
            guard<Error>(double.IsFinite(angle), () => new GeometryReason.Range<double>(angle)).ToFin())
            .Apply((_, _) => {
                Vector3D<double> unitAxis = axis.Unit;
                (double halfSine, double halfCosine) = double.SinCos(angle / 2d);
                double sine = 2d * halfSine * halfCosine;
                double cosine = halfCosine * halfCosine - halfSine * halfSine;
                double versine = 2d * halfSine * halfSine;
                Vector3D<double> rx = new(cosine + unitAxis.X * unitAxis.X * versine, unitAxis.Y * unitAxis.X * versine + unitAxis.Z * sine, unitAxis.Z * unitAxis.X * versine - unitAxis.Y * sine);
                Vector3D<double> ry = new(unitAxis.X * unitAxis.Y * versine - unitAxis.Z * sine, cosine + unitAxis.Y * unitAxis.Y * versine, unitAxis.Z * unitAxis.Y * versine + unitAxis.X * sine);
                Vector3D<double> rz = new(unitAxis.X * unitAxis.Z * versine + unitAxis.Y * sine, unitAxis.Y * unitAxis.Z * versine - unitAxis.X * sine, cosine + unitAxis.Z * unitAxis.Z * versine);
                return new AffineMap(rx, ry, rz, default, 1) {
                    Reverse = (new(rx.X, ry.X, rz.X), new(rx.Y, ry.Y, rz.Y), new(rx.Z, ry.Z, rz.Z), default),
                };
            }).As();

    [MethodShape]
    public static Fin<AffineMap> Validated(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z, Vector3D<double> translation, Option<double> singularityTolerance = default) {
        Error Singular() => new GeometryReason.Singular(x, y, z, translation);
        return from threshold in singularityTolerance.Match(
                   Some: static value => guard<Error>(value is >= 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(value)).ToFin().Map(_ => value),
                   None: static () => 32d * Precision.DoublePrecision)
               from finite in guard<Error>(x.IsFinite && y.IsFinite && z.IsFinite && translation.IsFinite,
                   () => new GeometryReason.Range<(Vector3D<double>, Vector3D<double>, Vector3D<double>, Vector3D<double>)>((x, y, z, translation))).ToFin()
               let size = (X: x.Extent, Y: y.Extent, Z: z.Extent)
               from axes in guard<Error>(size is ( > 0d, > 0d, > 0d), Singular).ToFin()
               let nx = x / size.X
               let ny = y / size.Y
               let nz = z / size.Z
               let r0 = ny.CrossExact(nz)
               let r1 = nz.CrossExact(nx)
               let r2 = nx.CrossExact(ny)
               let det = nx.Dot(r0)
               from regular in guard<Error>(double.Abs(det) > threshold && double.IsFinite(det), Singular).ToFin()
               let invX = new Vector3D<double>(r0.X / det / size.X, r1.X / det / size.Y, r2.X / det / size.Z)
               let invY = new Vector3D<double>(r0.Y / det / size.X, r1.Y / det / size.Y, r2.Y / det / size.Z)
               let invZ = new Vector3D<double>(r0.Z / det / size.X, r1.Z / det / size.Y, r2.Z / det / size.Z)
               let offset = -(invX * translation.X + invY * translation.Y + invZ * translation.Z)
               from representable in guard<Error>(invX.IsFinite && invY.IsFinite && invZ.IsFinite && offset.IsFinite, Singular).ToFin()
               select new AffineMap(x, y, z, translation, det > 0d ? 1 : -1) { Reverse = (invX, invY, invZ, offset) };
    }
}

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

        internal double Norm {
            get {
                (double ax, double ay, double az) = (double.Abs(vector.X), double.Abs(vector.Y), double.Abs(vector.Z));
                double peak = double.Max(ax, double.Max(ay, az));
                return peak switch {
                    0d => 0d,
                    >= 1e-150d and <= 1e150d => double.Sqrt(ax * ax + ay * ay + az * az),
                    > 0d and < double.PositiveInfinity => peak * (new Vector3D<double>(ax, ay, az) / peak).Length(),
                    _ => double.IsInfinity(ax) || double.IsInfinity(ay) || double.IsInfinity(az) ? double.PositiveInfinity : double.NaN,
                };
            }
        }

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
