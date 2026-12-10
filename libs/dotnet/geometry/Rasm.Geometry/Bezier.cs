using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using SuperLinq;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CubicBezier(Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End);

public sealed record HermiteStation(Vector3D<double> Point, Vector3D<double> In, Vector3D<double> Out);

public sealed record HermiteSpline {
    private HermiteSpline(Seq<HermiteStation> stations, bool closed) =>
        Spans = toSeq((closed ? stations + Seq(stations[0]) : stations).AsIterable().Window(2, static pair =>
            new CubicBezier(pair[0].Point, pair[0].Point + (pair[0].Out / 3d), pair[1].Point - (pair[1].In / 3d), pair[1].Point))).Strict();
    public Seq<CubicBezier> Spans { get; }

    public static Fin<HermiteSpline> Through(Seq<HermiteStation> stations) => Fault.Unless(stations.Count >= 2, GeometryRule.Count, stations.Count).Map(_ => new HermiteSpline(stations, closed: false));

    public static Fin<HermiteSpline> Tcb(Seq<Vector3D<double>> points, double tension, double continuity, double bias, bool closed) =>
        (Fault.Unless(points.Count >= 2, GeometryRule.Count, points.Count),
         Fault.Unless(double.IsFinite(tension) && double.IsFinite(continuity) && double.IsFinite(bias), GeometryRule.Range, (tension, continuity, bias)))
            .Apply((_, _) => {
                (double before, double after) = ((1d - tension) * (1d + bias) / 2d, (1d - tension) * (1d - bias) / 2d);
                Vector3D<double> first = closed ? points[^1] : points[0] + (points[0] - points[1]);
                Vector3D<double> last = closed ? points[0] : points[^1] + (points[^1] - points[^2]);
                return new HermiteSpline(toSeq((Seq(first) + points + Seq(last)).AsIterable().Window(3, span => (Before: before * (span[1] - span[0]), After: after * (span[2] - span[1])) switch {
                    var lean => new HermiteStation(span[1], ((1d - continuity) * lean.Before) + ((1d + continuity) * lean.After), ((1d + continuity) * lean.Before) + ((1d - continuity) * lean.After)),
                })).Strict(), closed);
            }).As();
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

    public static Fin<RationalQuadratic> Hyperbola(double a, double b, ParameterSpan u) =>
        from valid in Fault.Unless(double.IsFinite(a) && double.IsFinite(b) && a > 0d && b > 0d, GeometryRule.Range, (a, b))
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
    private readonly Matrix<double> _x;
    private readonly Matrix<double> _y;
    private readonly Matrix<double> _z;
    private readonly Matrix<double> _w;
    public Matrix<double> X => _x.Clone();
    public Matrix<double> Y => _y.Clone();
    public Matrix<double> Z => _z.Clone();
    public Matrix<double> W => _w.Clone();

    public static Fin<HomogeneousGrid> Validated(Matrix<double> x, Matrix<double> y, Matrix<double> z, Matrix<double> w) =>
        Fault.Unless(
                x.RowCount >= 2 && x.ColumnCount >= 2 && Seq(y, z, w).ForAll(component => component.RowCount == x.RowCount && component.ColumnCount == x.ColumnCount),
                GeometryRule.Shape,
                Seq(x, y, z, w).Map(static grid => (grid.RowCount, grid.ColumnCount)))
            .Map(_ => new HomogeneousGrid(x.Clone(), y.Clone(), z.Clone(), w.Clone()));

    internal HomogeneousGrid Bernstein(ParameterSpan u, ParameterSpan v) {
        (Matrix<double> rows, Matrix<double> columns) = (Basis(_x.RowCount - 1, u), Basis(_x.ColumnCount - 1, v));
        return new(Net(_x), Net(_y), Net(_z), Net(_w));

        Matrix<double> Net(Matrix<double> component) => rows * component.TransposeAndMultiply(columns);
    }

    private static Matrix<double> Basis(int degree, ParameterSpan span) =>
        Matrix<double>.Build.Dense(degree + 1, degree + 1, (row, power) => SpecialFunctions.Binomial(row, power) / SpecialFunctions.Binomial(degree, power))
        * Matrix<double>.Build.Dense(degree + 1, degree + 1, (power, column) => power <= column ? SpecialFunctions.Binomial(column, power) * double.Pow(span.Start, column - power) * double.Pow(span.Length, power) : 0d);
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
        Span<double> uBasis = basis.Span[..(UDegree + 1)];
        Span<double> vBasis = basis.Span.Slice(uBasis.Length, VDegree + 1);
        Span<double> wBasis = basis.Span[(uBasis.Length + vBasis.Length)..];
        Fill(uBasis, uvw.X);
        Fill(vBasis, uvw.Y);
        Fill(wBasis, uvw.Z);
        ReadOnlySpan<Vector3D<double>> controls = Controls.AsSpan();
        Vector3D<double> sum = new(0d, 0d, 0d);
        int index = 0;
        for (int w = 0; w <= WDegree; w++) {
            double across = wBasis[w];
            for (int v = 0; v <= VDegree; v++) {
                double row = across * vBasis[v];
                for (int u = 0; u <= UDegree; u++)
                    sum += controls[index++] * (row * uBasis[u]);
            }
        }
        return sum;

        static void Fill(Span<double> values, double at) {
            int degree = values.Length - 1;
            for (int term = 0; term < values.Length; term++)
                values[term] = SpecialFunctions.Binomial(degree, term) * double.Pow(at, term) * double.Pow(1d - at, degree - term);
        }
    }

    public static Fin<BezierVolume> Validated(int uDegree, int vDegree, int wDegree, Seq<Vector3D<double>> controls) =>
        (Fault.Unless(uDegree >= 1 && vDegree >= 1 && wDegree >= 1, GeometryRule.Range, (uDegree, vDegree, wDegree)),
         Fault.Unless(controls.Count == ((Int128)uDegree + 1) * (vDegree + 1L) * (wDegree + 1L), GeometryRule.Count, controls.Count))
            .Apply((_, _) => new BezierVolume(uDegree, vDegree, wDegree, controls.Strict())).As();
}
