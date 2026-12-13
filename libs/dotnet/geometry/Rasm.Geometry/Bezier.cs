using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using MathNet.Numerics.Distributions;
using MathNet.Numerics.LinearAlgebra;
using SuperLinq;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CubicBezier(Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End);

public sealed record HermiteStation(Vector3D<double> Point, Vector3D<double> In, Vector3D<double> Out);

public sealed record HermiteSpline {
    private HermiteSpline(Seq<HermiteStation> stations)
        => Spans = stations.Zip(stations.Tail, static (start, end) => new CubicBezier(start.Point, start.Point + (start.Out / 3d), end.Point - (end.In / 3d), end.Point)).Strict();
    public Seq<CubicBezier> Spans { get; }

    public static Fin<HermiteSpline> Through(Seq<HermiteStation> stations) => Fault.Unless(stations.Count >= 2, GeometryRule.Count, stations.Count).Map(_ => new HermiteSpline(stations));

    public static Fin<HermiteSpline> Tcb(Seq<Vector3D<double>> points, double tension, double continuity, double bias, bool closed)
        => from valid in (Fault.Unless(points.Count >= 2, GeometryRule.Count, points.Count),
             Fault.Unless(double.IsFinite(tension) && double.IsFinite(continuity) && double.IsFinite(bias), GeometryRule.Range, (tension, continuity, bias)))
                .Apply(static (_, _) => unit).As()
           let before = (1d - tension) * (1d + bias) / 2d
           let after = (1d - tension) * (1d - bias) / 2d
           let path = closed ? points[^1].Cons(points) + points.Take(2) : (points[0] + (points[0] - points[1])).Cons(points).Add(points[^1] + (points[^1] - points[^2]))
           select new HermiteSpline(toSeq(path.Window(3, span => (before * (span[1] - span[0]), after * (span[2] - span[1])) switch {
               var (arriving, leaving) => new HermiteStation(span[1], ((1d - continuity) * arriving) + ((1d + continuity) * leaving), ((1d + continuity) * arriving) + ((1d - continuity) * leaving)),
           })).Strict());
}

[ValueObject<double>(SkipFactoryMethods = true)]
public sealed partial class ConicRho {
    public static Fin<ConicRho> Validated(double value) => Fault.Unless(value is > 0d and < 1d, GeometryRule.Range, value).Map(_ => new ConicRho(value));
}

public sealed record RationalQuadratic {
    private RationalQuadratic(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, double weight) => (Start, Apex, End, Weight) = (start, apex, end, weight);
    public Vector3D<double> Start { get; }
    public Vector3D<double> Apex { get; }
    public Vector3D<double> End { get; }
    public double Weight { get; }

    public static RationalQuadratic Rho(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, ConicRho rho) => new(start, apex, end, (double)rho / (1d - (double)rho));

    public static Fin<RationalQuadratic> Hyperbola(double a, double b, ParameterSpan u)
        => from valid in Fault.Unless((a, b) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity), GeometryRule.Range, (a, b))
           let weight = double.Cosh(u.Length / 2d)
           let start = Branch(a, b, u.Start)
           let apex = Branch(a, b, u.Start + (u.Length / 2d)) / weight
           let end = Branch(a, b, u.End)
           from finite in Fault.Unless(double.IsFinite(weight) && start.IsFinite && apex.IsFinite && end.IsFinite, GeometryRule.Range, (a, b, u))
           select new RationalQuadratic(start, apex, end, weight);

    private static Vector3D<double> Branch(double a, double b, double t) => new(a * double.Cosh(t), b * double.Sinh(t), 0d);
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class HomogeneousGrid {
    private readonly Seq<Matrix<double>> _components;
    public Matrix<double> X => _components[0].Clone();
    public Matrix<double> Y => _components[1].Clone();
    public Matrix<double> Z => _components[2].Clone();
    public Matrix<double> W => _components[3].Clone();

    public static Fin<HomogeneousGrid> Validated(Matrix<double> x, Matrix<double> y, Matrix<double> z, Matrix<double> w)
        => from components in Fin.Succ(Seq(x, y, z, w))
           let shapes = components.Map(static component => (component.RowCount, component.ColumnCount))
           from valid in Fault.Unless(shapes.Distinct() is [( >= 2, >= 2)], GeometryRule.Shape, shapes)
           select new HomogeneousGrid(components.Map(static component => component.Clone()).Strict());

    internal HomogeneousGrid Bernstein(ParameterSpan u, ParameterSpan v)
        => new(_components.Map(component => Bernstein(component, u, v)).Strict());

    private static Matrix<double> Bernstein(Matrix<double> power, ParameterSpan u, ParameterSpan v) {
        (int rows, int columns) = (power.RowCount, power.ColumnCount);
        double[] storage = power.ToColumnMajorArray();
        Span<double> coefficients = storage;
        for (int column = 0; column < columns; column++)
            Substitute(coefficients.Slice(column * rows, rows), 1, u);
        for (int row = 0; row < rows; row++)
            Substitute(coefficients[row..], rows, v);
        return Matrix<double>.Build.Dense(rows, columns, storage);

        static void Substitute(Span<double> line, int stride, ParameterSpan span) {
            int last = (line.Length - 1) / stride * stride;
            // Horner multiplication by (1-t)*Start + t*End adds one Bernstein control at each step.
            for (int first = last - stride; first >= 0; first -= stride) {
                int degree = (last - first) / stride;
                double step = 1d / degree;
                double constant = line[first];
                line[first] = double.FusedMultiplyAdd(span.Start, line[first + stride], constant);
                for (int k = 1; k < degree; k++) {
                    int at = first + (k * stride);
                    double ratio = k * step;
                    line[at] = double.FusedMultiplyAdd(span.End * ratio, line[at], double.FusedMultiplyAdd(span.Start * (1d - ratio), line[at + stride], constant));
                }

                line[last] = double.FusedMultiplyAdd(span.End, line[last], constant);
            }
        }
    }
}

public sealed record PolynomialPatch(HomogeneousGrid Power, ParameterSpan U, ParameterSpan V) {
    public HomogeneousGrid Net => Power.Bernstein(U, V);
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class BezierVolume {
    public int UDegree { get; }
    public int VDegree { get; }
    public int WDegree { get; }
    public Seq<Vector3D<double>> Controls { get; }

    public Vector3D<double> At(Vector3D<double> uvw) {
        using SpanOwner<double> basis = SpanOwner<double>.Allocate(UDegree + VDegree + WDegree + 3);
        Span<double> uBasis = Bernstein(basis.Span[..(UDegree + 1)], uvw.X);
        Span<double> vBasis = Bernstein(basis.Span.Slice(uBasis.Length, VDegree + 1), uvw.Y);
        Span<double> wBasis = Bernstein(basis.Span[(uBasis.Length + vBasis.Length)..], uvw.Z);
        ReadOnlySpan<Vector3D<double>> controls = Controls.AsSpan();
        Vector3D<double> sum = new(0d, 0d, 0d);
        int index = 0;
        foreach (double across in wBasis)
            foreach (double along in vBasis) {
                double row = across * along;
                foreach (double weight in uBasis)
                    sum += controls[index++] * (row * weight);
            }

        return sum;

        static Span<double> Bernstein(Span<double> values, double at) {
            int degree = values.Length - 1;
            bool interpolates = at is >= 0d and <= 1d;
            (double logAt, double logRest) = interpolates ? default : (double.Log(double.Abs(at)), double.Log(double.Abs(1d - at)));
            for (int term = 0; term <= degree; term++) {
                int rest = degree - term;
                values[term] = interpolates
                    ? Binomial.PMF(at, degree, term)
                    : double.CopySign(double.Exp(SpecialFunctions.BinomialLn(degree, term) + (term * logAt) + (rest * logRest)), int.IsEvenInteger(at < 0d ? term : rest) ? 1d : -1d);
            }

            return values;
        }
    }

    public static Fin<BezierVolume> Validated(int uDegree, int vDegree, int wDegree, Seq<Vector3D<double>> controls)
        => (Fault.Unless((uDegree, vDegree, wDegree) is ( >= 1, >= 1, >= 1), GeometryRule.Range, (uDegree, vDegree, wDegree)),
         Fault.Unless(controls.Count == ((Int128)uDegree + 1) * (vDegree + 1L) * (wDegree + 1L), GeometryRule.Count, controls.Count))
            .Apply((_, _) => new BezierVolume(uDegree, vDegree, wDegree, controls.Strict())).As();
}
