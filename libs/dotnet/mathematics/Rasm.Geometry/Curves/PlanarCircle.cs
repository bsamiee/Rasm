using System.Numerics;

namespace Rasm.Geometry.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PlanarCircle(Complex Center, double Radius) {
    public Complex At(double angle) => Center + Complex.FromPolarCoordinates(Radius, angle);

    public double Distance(Complex point) => Complex.Abs(point - Center) - Radius;

    public static Fin<PlanarCircle> Centered(Complex first, Complex second, Complex through, Complex direction) {
        Complex chord = second - first;
        Complex center = through + direction * (chord.Dot(first / 2d + second / 2d - through) / chord.Dot(direction));
        double radius = Complex.Abs(center - first);
        return guard<Error>(chord != Complex.Zero && Complex.IsFinite(center) && radius is > 0d and < double.PositiveInfinity,
            () => new GeometryReason.Degenerate<(Complex, Complex, Complex, Complex)>((first, second, through, direction))).ToFin()
            .Map(_ => new PlanarCircle(center, radius));
    }

    public static Fin<PlanarCircle> Through(Complex first, Complex second, Complex third) {
        Complex u = second - first;
        Complex v = third - first;
        double scale = double.Max(Complex.Abs(u), Complex.Abs(v));
        Complex su = u / scale;
        Complex sv = v / scale;
        double determinant = 2d * su.Cross(sv);
        double u2 = su.Dot(su);
        double v2 = sv.Dot(sv);
        Complex offset = new Complex(Vectors.Determinant2(sv.Imaginary, u2, su.Imaginary, v2), Vectors.Determinant2(su.Real, v2, sv.Real, u2)) / determinant * scale;
        Complex center = first + offset;
        double radius = Complex.Abs(offset);
        return guard<Error>(scale is > 0d and < double.PositiveInfinity && double.Abs(determinant) > 0d && Complex.IsFinite(center) && radius is > 0d and < double.PositiveInfinity,
            () => new GeometryReason.Degenerate<(Complex, Complex, Complex)>((first, second, third))).ToFin()
            .Map(_ => new PlanarCircle(center, radius));
    }

    public Seq<Complex> Crossings(PlanarCircle other, double tolerance) {
        Complex axis = other.Center - Center;
        double distance = Complex.Abs(axis);
        double outer = distance - Radius - other.Radius;
        double inner = double.Abs(Radius - other.Radius) - distance;
        return other.Radius is > 0d and < double.PositiveInfinity && distance > tolerance && double.IsFinite(distance)
            ? Chord(axis / distance, distance / 2d + (Radius - other.Radius) / distance * (Radius / 2d + other.Radius / 2d), double.Max(inner, outer), tolerance)
            : [];
    }

    public Seq<Complex> Crossings(Complex through, Complex direction, double tolerance) {
        double length = Complex.Abs(direction);
        Complex normal = Complex.ImaginaryOne * direction / length;
        double along = normal.Dot(through - Center);
        return length is > 0d and < double.PositiveInfinity ? Chord(normal, along, double.Abs(along) - Radius, tolerance) : [];
    }

    public Seq<Complex> TangentsFrom(Complex point, double tolerance) {
        Complex delta = point - Center;
        double distance = Complex.Abs(delta);
        double cosine = Radius / distance;
        double sine = double.Sqrt(double.Max(0d, (1d - cosine) * (1d + cosine)));
        Complex radial = delta / distance * Radius;
        return (Radius, distance) switch {
            ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity) when Complex.IsFinite(point) && tolerance is >= 0d and < double.PositiveInfinity && distance >= Radius - tolerance
                => distance <= Radius + tolerance || sine is 0d
                    ? [Center + radial]
                    : [Center + radial * new Complex(cosine, sine), Center + radial * new Complex(cosine, -sine)],
            _ => [],
        };
    }

    private Seq<Complex> Chord(Complex normal, double along, double gap, double tolerance) {
        Complex middle = Center + normal * along;
        double projection = double.Abs(along / Radius);
        Complex half = normal * Complex.ImaginaryOne * (Radius * double.Sqrt(double.Max(0d, (1d - projection) * (1d + projection))));
        return gap switch {
            _ when !(Radius is > 0d and < double.PositiveInfinity && gap <= tolerance && Complex.IsFinite(middle)) => [],
            _ when gap >= -tolerance || half == Complex.Zero => [middle],
            _ => [middle + half, middle - half],
        };
    }
}
