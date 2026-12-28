using System.Numerics;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra.Double;
using MathNet.Numerics.Statistics;

namespace Rasm.Geometry;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AffineMap {
    public static AffineMap Identity { get; } = new(new(1d, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), default, 1) {
        Reverse = (new(1d, 0d, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), default),
    };

    public Vector3D<double> X { get; }
    public Vector3D<double> Y { get; }
    public Vector3D<double> Z { get; }
    public Vector3D<double> Translation { get; }
    public int Orientation { get; }

    private (Vector3D<double> X, Vector3D<double> Y, Vector3D<double> Z, Vector3D<double> Translation) Reverse { get; init; }

    private AffineMap(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z, Vector3D<double> translation, int orientation)
        => (X, Y, Z, Translation, Orientation) = (x, y, z, translation, orientation);

    public double Determinant => X.CrossExact(Y).Dot(Z);

    [MethodShape]
    public static Fin<AffineMap> Validated(Vector3D<double> x, Vector3D<double> y, Vector3D<double> z, Vector3D<double> translation, Option<double> singularityTolerance = default)
        => from threshold in Fault.Ensure(singularityTolerance.IfNone(32d * Precision.DoublePrecision), static value => value is >= 0d and < double.PositiveInfinity, GeometryReason.OutOfRange)
           from finite in Fault.Unless(x.IsFinite && y.IsFinite && z.IsFinite && translation.IsFinite, GeometryReason.OutOfRange, (x, y, z, translation))
           let size = (X: x.Extent, Y: y.Extent, Z: z.Extent)
           from axes in Fault.Unless(size is ( > 0d, > 0d, > 0d), GeometryReason.Singular, (x, y, z, translation))
           let nx = x / size.X
           let ny = y / size.Y
           let nz = z / size.Z
           let r0 = ny.CrossExact(nz)
           let r1 = nz.CrossExact(nx)
           let r2 = nx.CrossExact(ny)
           let det = nx.Dot(r0)
           from regular in Fault.Unless(double.Abs(det) > threshold && double.IsFinite(det), GeometryReason.Singular, (x, y, z, translation))
           let invX = new Vector3D<double>(r0.X / det / size.X, r1.X / det / size.Y, r2.X / det / size.Z)
           let invY = new Vector3D<double>(r0.Y / det / size.X, r1.Y / det / size.Y, r2.Y / det / size.Z)
           let invZ = new Vector3D<double>(r0.Z / det / size.X, r1.Z / det / size.Y, r2.Z / det / size.Z)
           let offset = -(invX * translation.X + invY * translation.Y + invZ * translation.Z)
           from representable in Fault.Unless(invX.IsFinite && invY.IsFinite && invZ.IsFinite && offset.IsFinite, GeometryReason.Singular, (x, y, z, translation))
           select new AffineMap(x, y, z, translation, det > 0d ? 1 : -1) { Reverse = (invX, invY, invZ, offset) };

    public static Fin<AffineMap> FromTranslation(Vector3D<double> offset)
        => Fault.Unless(offset.IsFinite, GeometryReason.OutOfRange, offset)
            .Map(_ => new AffineMap(Identity.X, Identity.Y, Identity.Z, offset, Identity.Orientation) {
                Reverse = (Identity.X, Identity.Y, Identity.Z, -offset),
            });

    public static Fin<AffineMap> FromScale(Vector3D<double> factors)
        => Validated(new(factors.X, 0d, 0d), new(0d, factors.Y, 0d), new(0d, 0d, factors.Z), default);

    public static Fin<AffineMap> FromRotation(Vector3D<double> axis, double angle)
        => (Fault.Unless(axis.IsFinite && axis.IsNonZero, GeometryReason.Degenerate, axis),
            Fault.Unless(double.IsFinite(angle), GeometryReason.OutOfRange, angle))
            .Apply((_, _) => {
                Vector3D<double> unitAxis = axis.Unit;
                (double halfSine, double halfCosine) = double.SinCos(angle / 2d);
                double sine = 2d * halfSine * halfCosine;
                double cosine = halfCosine * halfCosine - halfSine * halfSine;
                double versine = 2d * halfSine * halfSine;
                Vector3D<double> Rotate(Vector3D<double> vector)
                    => cosine * vector + sine * unitAxis.CrossExact(vector) + versine * unitAxis.Dot(in vector) * unitAxis;
                (Vector3D<double> rx, Vector3D<double> ry, Vector3D<double> rz) = (Rotate(Identity.X), Rotate(Identity.Y), Rotate(Identity.Z));
                return new AffineMap(rx, ry, rz, default, Identity.Orientation) {
                    Reverse = (new(rx.X, ry.X, rz.X), new(rx.Y, ry.Y, rz.Y), new(rx.Z, ry.Z, rz.Z), default),
                };
            }).As();

    public static Fin<AffineMap> FromReflection(Vector3D<double> through, Vector3D<double> normal)
        => (Fault.Unless(through.IsFinite, GeometryReason.OutOfRange, through),
            Fault.Unless(normal.IsFinite && normal.IsNonZero, GeometryReason.Degenerate, normal))
            .Apply((_, _) => {
                Vector3D<double> across = normal.Unit;
                Vector3D<double> Reflect(Vector3D<double> vector) => vector - 2d * across.Dot(in vector) * across;
                (Vector3D<double> X, Vector3D<double> Y, Vector3D<double> Z, Vector3D<double> Translation) mirror
                    = (Reflect(Identity.X), Reflect(Identity.Y), Reflect(Identity.Z), 2d * across.Dot(in through) * across);
                return new AffineMap(mirror.X, mirror.Y, mirror.Z, mirror.Translation, -Identity.Orientation) { Reverse = mirror };
            }).As();

    public AffineMap Inverse() => new(Reverse.X, Reverse.Y, Reverse.Z, Reverse.Translation, Orientation) { Reverse = (X, Y, Z, Translation) };

    public Vector3D<T> Apply<T>(Vector3D<T> point) where T : unmanaged, IFloatingPointIeee754<T> => ApplyVector(point) + Translation.To<T>();

    public Vector3D<T> ApplyVector<T>(Vector3D<T> vector) where T : unmanaged, IFloatingPointIeee754<T>
        => X.To<T>() * vector.X + Y.To<T>() * vector.Y + Z.To<T>() * vector.Z;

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

    internal Option<(double Minimum, double Mean, double Maximum)> Stretch(double tolerance)
        => double.IsFinite(tolerance) ? PrincipalStretches().Filter(stretch => stretch.Maximum / stretch.Minimum - 1d <= tolerance) : None;
}
