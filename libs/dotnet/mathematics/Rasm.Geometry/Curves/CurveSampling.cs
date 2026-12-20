using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CurveSampling {
    internal static Fin<Unit> Tolerance(double chordTolerance, int maxDepth, int minimumDepth = 0)
        => (guard<Error>(chordTolerance is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(chordTolerance)).ToFin(),
            guard<Error>(maxDepth >= minimumDepth && maxDepth <= 20, () => new GeometryReason.Range<int>(maxDepth)).ToFin())
            .Apply(static (_, _) => unit).As();

    internal static Seq<TResult> Ends<TPanel, TResult>(TPanel panel, double first, double last, int depth,
        Func<TPanel, int, Option<(TPanel First, TPanel Second)>> refine, Func<TPanel, double, double, TResult> end) {
        double middle = double.Lerp(first, last, 0.5d);
        return (depth > 0 && first < middle && middle < last ? refine(panel, depth) : None)
            .Match(Some: halves => Ends(halves.First, first, middle, depth - 1, refine, end) + Ends(halves.Second, middle, last, depth - 1, refine, end),
                None: () => [end(panel, first, last)]);
    }

    internal static double Curvature(Vector3D<double> velocity, Vector3D<double> acceleration) => velocity.Norm switch {
        > 0d and < double.PositiveInfinity and var speed => (velocity / speed).CrossExact(acceleration / speed).Norm / speed,
        _ => 0d,
    };

    internal static double ChordDistance(Vector3D<double> point, Vector3D<double> start, Vector3D<double> end) {
        Vector3D<double> chord = end - start;
        Vector3D<double> offset = point - start;
        return chord.Norm switch {
            > 0d and < double.PositiveInfinity and var length => (offset - double.Clamp((offset / length).Dot(chord / length), 0d, 1d) * chord).Norm,
            _ => offset.Norm,
        };
    }

    internal static (double Min, double Max) Extrema(double start, double end, (double A, double B, double C) derivative, Func<double, double> value)
        => InteriorRoots(derivative.A, derivative.B, derivative.C).Map(value).Fold((Min: double.Min(start, end), Max: double.Max(start, end)),
            static (bounds, at) => (double.Min(bounds.Min, at), double.Max(bounds.Max, at)));

    private static Seq<double> InteriorRoots(double a, double b, double c) {
        double scale = double.MaxMagnitude(a, double.MaxMagnitude(b, c));
        return a switch {
            0d when -c / b is > 0d and < 1d and var root => [root],
            0d => [],
            _ when double.IsFinite(scale) => Real(FindRoots.Quadratic(c / scale, b / scale, a / scale)),
            _ => [],
        };

        static Seq<double> Real((System.Numerics.Complex First, System.Numerics.Complex Second) roots)
            => Seq(roots.First, roots.Second).Choose(static root => root is { Imaginary: 0d, Real: > 0d and < 1d and var value } ? Some(value) : None);
    }
}
