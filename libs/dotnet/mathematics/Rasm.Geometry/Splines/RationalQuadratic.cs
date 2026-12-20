using Rasm.Geometry.Curves;
using Rasm.Geometry.Fields;
using MathNet.Numerics;

namespace Rasm.Geometry.Splines;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<double>]
[ValidationError<GeometryReason>]
public sealed partial class ConicRho {
    [MethodShape]
    public static Fin<ConicRho> Validated(double value) => TryCreate(value, out ConicRho? rho, out GeometryReason? fault) ? rho : fault;

    static partial void ValidateFactoryArguments(ref GeometryReason? validationError, ref double value) => validationError = value is > 0d and < 1d ? null : new GeometryReason.Range<double>(value);
}

public sealed record RationalQuadratic {
    private RationalQuadratic(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, double weight) => (Start, Apex, End, Weight) = (start, apex, end, weight);
    public Vector3D<double> Start { get; }
    public Vector3D<double> Apex { get; }
    public Vector3D<double> End { get; }
    public double Weight { get; }

    public Bounds Bounds {
        get {
            (double Min, double Max) AxisRange(double p0, double p1, double p2) {
                double d1 = p1 - p0;
                double d2 = p2 - p0;
                double scale = double.Max(1d, Weight);
                double w = Weight / scale;
                return CurveSampling.Extrema(p0, p2, ((w - 1d / scale) * d2, d2 / scale - 2d * w * d1, w * d1), t => {
                    (double start, double apex, double end, double total) = Basis(t);
                    return start / total * p0 + apex / total * p1 + end / total * p2;
                });
            }

            (double minX, double maxX) = AxisRange(Start.X, Apex.X, End.X);
            (double minY, double maxY) = AxisRange(Start.Y, Apex.Y, End.Y);
            (double minZ, double maxZ) = AxisRange(Start.Z, Apex.Z, End.Z);
            return Bounds.Of(new(minX, minY, minZ), new(maxX, maxY, maxZ));
        }
    }

    private (double Start, double Apex, double End, double Total) Basis(double t) {
        double complement = 1d - t;
        double scale = double.Max(1d, Weight);
        double start = complement * (complement / scale);
        double apex = 2d * complement * t * (Weight / scale);
        double end = t * (t / scale);
        return (start, apex, end, start + apex + end);
    }

    public Vector3D<double> At(double t) => Point(Basis(t));

    private Vector3D<double> Point((double Start, double Apex, double End, double Total) basis)
        => basis.Start / basis.Total * Start + basis.Apex / basis.Total * Apex + basis.End / basis.Total * End;

    public Vector3D<double> Derivative(double t) {
        (double Start, double Apex, double End, double Total) basis = Basis(t);
        Vector3D<double> point = Point(basis);
        double scale = double.Max(1d, Weight);
        return t switch {
            0d => (Apex - Start) * Weight * 2d,
            1d => (End - Apex) * Weight * 2d,
            _ => ((t - 1d) / scale * (Start - point) + (1d - 2d * t) * (Weight / scale) * (Apex - point)
                + t / scale * (End - point)) / basis.Total * 2d,
        };
    }

    public double Length(double relativeAccuracy = 1e-10d)
        => Integrate.GaussKronrod(t => Derivative(t).Norm, 0d, 1d, relativeAccuracy);

    public Fin<(RationalQuadratic First, RationalQuadratic Second)> Split(double t)
        => guard<Error>(t is > 0d and < 1d, () => new GeometryReason.Range<double>(t)).ToFin()
            .Map(_ => {
                (Net left, Net right) = new Net(Start, Apex, End, (1d, Weight, 1d)).Split(t);
                return (left.Normalized(), right.Normalized());
            });

    public Fin<Seq<(double Parameter, Vector3D<double> Point)>> Sample(double chordTolerance, int maxDepth = 12)
        => CurveSampling.Tolerance(chordTolerance, maxDepth).Map(_ => (Parameter: 0d, Point: Start).Cons(
            CurveSampling.Ends(new Net(Start, Apex, End, (1d, Weight, 1d)), 0d, 1d, maxDepth,
                (panel, _) => CurveSampling.ChordDistance(panel.Apex, panel.Start, panel.End) <= chordTolerance ? None : Some(panel.Split(0.5d)),
                static (panel, _, last) => (Parameter: last, Point: panel.End))).Strict());

    private readonly record struct Net(Vector3D<double> Start, Vector3D<double> Apex, Vector3D<double> End, (double Start, double Apex, double End) Weight) {
        internal (Net First, Net Second) Split(double t) {
            (Vector3D<double> left, double wa) = Blend(Start, Weight.Start, Apex, Weight.Apex);
            (Vector3D<double> right, double wb) = Blend(Apex, Weight.Apex, End, Weight.End);
            (Vector3D<double> middle, double wm) = Blend(left, wa, right, wb);
            return (new Net(Start, left, middle, (Weight.Start, wa, wm)), new Net(middle, right, End, (wm, wb, Weight.End)));

            (Vector3D<double>, double) Blend(Vector3D<double> first, double a, Vector3D<double> last, double b) {
                (double x, double y) = ((1d - t) * a, t * b);
                double w = x + y;
                return (x / w * first + y / w * last, w);
            }
        }

        internal RationalQuadratic Normalized()
            => new(Start, Apex, End, Weight.Apex / double.Sqrt(Weight.Start) / double.Sqrt(Weight.End));
    }

    // --- [CONSTRUCTION]

    public static Fin<RationalQuadratic> Validated(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, double weight)
        => (guard<Error>(start.IsFinite && apex.IsFinite && end.IsFinite,
                () => new GeometryReason.Range<(Vector3D<double>, Vector3D<double>, Vector3D<double>)>((start, apex, end))).ToFin(),
            guard<Error>(weight is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(weight)).ToFin())
            .Apply((_, _) => new RationalQuadratic(start, apex, end, weight)).As();

    public static Fin<RationalQuadratic> Rho(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, ConicRho rho)
        => guard<Error>(start.IsFinite && apex.IsFinite && end.IsFinite,
                () => new GeometryReason.Range<(Vector3D<double>, Vector3D<double>, Vector3D<double>)>((start, apex, end))).ToFin()
            .Map(_ => new RationalQuadratic(start, apex, end, (double)rho / (1d - (double)rho)));

    public static Fin<RationalQuadratic> Hyperbola(double a, double b, ParameterSpan u)
        => Conic(a, b, u, double.Cosh, static (x, y, t) => new(x * double.Cosh(t), y * double.Sinh(t), 0d));

    public static Fin<RationalQuadratic> Ellipse(double a, double b, ParameterSpan angle)
        => guard<Error>(angle.Length < double.Pi, () => new GeometryReason.Range<ParameterSpan>(angle)).ToFin()
            .Bind(_ => Conic(a, b, angle, double.Cos, Elliptic));

    private static Fin<RationalQuadratic> Conic(double a, double b, ParameterSpan span, Func<double, double> weightAt,
        Func<double, double, double, Vector3D<double>> pointAt)
        => from valid in guard<Error>((a, b) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity),
            () => new GeometryReason.Range<(double, double)>((a, b))).ToFin()
           let weight = weightAt(span.Length / 2d)
           let start = pointAt(a, b, span.Start)
           let apex = pointAt(a, b, span.At(0.5d)) / weight
           let end = pointAt(a, b, span.End)
           from finite in guard<Error>(weight is > 0d and < double.PositiveInfinity && start.IsFinite && apex.IsFinite && end.IsFinite,
               () => new GeometryReason.Range<(double, double, ParameterSpan)>((a, b, span))).ToFin()
           select new RationalQuadratic(start, apex, end, weight);

    private static Vector3D<double> Elliptic(double a, double b, double theta) {
        (double sine, double cosine) = double.SinCos(theta);
        return new(a * cosine, b * sine, 0d);
    }
}
