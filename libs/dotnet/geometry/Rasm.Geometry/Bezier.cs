using System.Diagnostics.CodeAnalysis;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct CubicBezier(Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End);

public readonly record struct HermiteStation(Vector3D<double> Point, Vector3D<double> In, Vector3D<double> Out);

public sealed record HermiteSpline {
    private HermiteSpline(Seq<CubicBezier> spans) => Spans = spans;
    public Seq<CubicBezier> Spans { get; }

    public static Fin<HermiteSpline> Through(Seq<HermiteStation> stations)
        => Fault.Unless(stations.Count >= 2, GeometryReason.Count, stations.Count)
            .Map(_ => new HermiteSpline(stations.Zip(stations.Tail, static (start, end) => new CubicBezier(start.Point, start.Point + (start.Out / 3d), end.Point - (end.In / 3d), end.Point)).Strict()));

    public static Fin<HermiteSpline> Tcb(Seq<Vector3D<double>> points, double tension, double continuity, double bias, bool closed)
        => (Fault.Unless(points.Count >= 2, GeometryReason.Count, points.Count),
            Fault.Unless(double.IsFinite(tension) && double.IsFinite(continuity) && double.IsFinite(bias), GeometryReason.Range, (tension, continuity, bias)))
            .Apply((_, _) => {
                ImmutableArray<Vector3D<double>> stations = [.. points];
                int spans = closed ? stations.Length : stations.Length - 1;
                (double before, double after) = ((1d - tension) * (1d + bias) / 6d, (1d - tension) * (1d - bias) / 6d);
                (double sharp, double smooth) = (1d - continuity, 1d + continuity);
                Vector3D<double> Chord(int span) => stations[(span + 1) % stations.Length] - stations[span];
                return new HermiteSpline(toSeq(Enumerable.Range(0, spans).Select(span => {
                    (Vector3D<double> start, Vector3D<double> end, Vector3D<double> chord) = (stations[span], stations[(span + 1) % stations.Length], Chord(span));
                    (Vector3D<double> arriving, Vector3D<double> leaving) = closed
                        ? (Chord((span + spans - 1) % spans), Chord((span + 1) % spans))
                        : (Chord(int.Max(span - 1, 0)), Chord(int.Min(span + 1, spans - 1)));
                    return new CubicBezier(start, start + (smooth * before * arriving) + (sharp * after * chord), end - (sharp * before * chord) - (smooth * after * leaving), end);
                }).ToArray()));
            }).As();
}

[ValueObject<double>(SkipFactoryMethods = true)]
public sealed partial class ConicRho {
    public static Fin<ConicRho> Validated(double value) => Fault.Unless(value is > 0d and < 1d, GeometryReason.Range, value).Map(_ => new ConicRho(value));
}

public sealed record RationalQuadratic {
    private RationalQuadratic(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, double weight) => (Start, Apex, End, Weight) = (start, apex, end, weight);
    public Vector3D<double> Start { get; }
    public Vector3D<double> Apex { get; }
    public Vector3D<double> End { get; }
    public double Weight { get; }

    public static RationalQuadratic Rho(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, ConicRho rho) => new(start, apex, end, (double)rho / (1d - (double)rho));

    public static Fin<RationalQuadratic> Hyperbola(double a, double b, ParameterSpan u)
        => from valid in Fault.Unless((a, b) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity), GeometryReason.Range, (a, b))
           let weight = double.Cosh(u.Length / 2d)
           let start = Branch(a, b, u.Start)
           let apex = Branch(a, b, u.Start + (u.Length / 2d)) / weight
           let end = Branch(a, b, u.End)
           from finite in Fault.Unless(double.IsFinite(weight) && start.IsFinite && apex.IsFinite && end.IsFinite, GeometryReason.Range, (a, b, u))
           select new RationalQuadratic(start, apex, end, weight);

    private static Vector3D<double> Branch(double a, double b, double t) => new(a * double.Cosh(t), b * double.Sinh(t), 0d);
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class HomogeneousGrid {
    private readonly Seq<Vector256<double>> _cells;
    public int Rows { get; }
    public int Columns { get; }
    public Matrix<double> X => Component(0);
    public Matrix<double> Y => Component(1);
    public Matrix<double> Z => Component(2);
    public Matrix<double> W => Component(3);
    public Vector256<double> this[int row, int column] => _cells[(row * Columns) + column];

    public static Fin<HomogeneousGrid> Validated(Matrix<double> x, Matrix<double> y, Matrix<double> z, Matrix<double> w)
        => from components in Fin.Succ(Seq(x, y, z, w))
           let shapes = components.Map(static component => (component.RowCount, component.ColumnCount))
           from valid in Fault.Unless(shapes.Distinct() is [( >= 2, >= 2)], GeometryReason.Shape, shapes)
           select new HomogeneousGrid(
               toSeq(Enumerable.Range(0, x.RowCount * x.ColumnCount)
                   .Select(cell => int.DivRem(cell, x.ColumnCount))
                   .Select(at => Vector256.Create(x[at.Quotient, at.Remainder], y[at.Quotient, at.Remainder], z[at.Quotient, at.Remainder], w[at.Quotient, at.Remainder])).ToArray()),
               x.RowCount, x.ColumnCount);

    internal HomogeneousGrid Bernstein(ParameterSpan u, ParameterSpan v)
        => new(toSeq(Transposed(Bernstein(Transposed(Bernstein([.. _cells], Columns, u), Columns), Rows, v), Rows)), Rows, Columns);

    private Matrix<double> Component(int lane) => Matrix<double>.Build.Dense(Rows, Columns, (row, column) => _cells[(row * Columns) + column][lane]);

    private static Vector256<double>[] Transposed(Vector256<double>[] cells, int columns)
        => [.. Enumerable.Range(0, cells.Length).Select(cell => cells[(cell % (cells.Length / columns) * columns) + (cell / (cells.Length / columns))])];

    private static Vector256<double>[] Bernstein(Vector256<double>[] power, int lanes, ParameterSpan span)
        => Enumerable.Range(1, (power.Length / lanes) - 1).Aggregate(power[^lanes..], (held, degree) =>
            [.. Enumerable.Range(0, (degree + 1) * lanes).Select(cell =>
                power[power.Length - ((degree + 1) * lanes) + (cell % lanes)]
                + (cell < lanes ? default : held[cell - lanes] * (span.End * (cell / lanes) / degree))
                + (cell < held.Length ? held[cell] * (span.Start * (degree - (cell / lanes)) / degree) : default))]);
}

public sealed record PolynomialPatch(HomogeneousGrid Power, ParameterSpan U, ParameterSpan V) {
    public HomogeneousGrid Net => Power.Bernstein(U, V);
}

public sealed record BezierVolume {
    private readonly (BernsteinBasis U, BernsteinBasis V, BernsteinBasis W) _bases;
    private BezierVolume(int uDegree, int vDegree, int wDegree, Seq<Vector3D<double>> controls) => (_bases, Controls) = ((new(uDegree), new(vDegree), new(wDegree)), controls);
    public int UDegree => _bases.U.Degree;
    public int VDegree => _bases.V.Degree;
    public int WDegree => _bases.W.Degree;
    public Seq<Vector3D<double>> Controls { get; }

    public Vector3D<double> At(Vector3D<double> uvw) {
        int line = 3 * (UDegree + 1);
        int sheet = line * (VDegree + 1);
        using SpanOwner<double> scratch = SpanOwner<double>.Allocate(sheet + line + 3 + int.Max(UDegree, int.Max(VDegree, WDegree)) + 1, AllocationMode.Clear);
        Span<double> weights = scratch.Span[(sheet + line + 3)..];
        ReadOnlySpan<double> acrossW = Blended(MemoryMarshal.Cast<Vector3D<double>, double>(Controls.AsSpan()), _bases.W.At(uvw.Z, weights), scratch.Span[..sheet]);
        ReadOnlySpan<double> acrossV = Blended(acrossW, _bases.V.At(uvw.Y, weights), scratch.Span.Slice(sheet, line));
        return MemoryMarshal.Cast<double, Vector3D<double>>(Blended(acrossV, _bases.U.At(uvw.X, weights), scratch.Span.Slice(sheet + line, 3)))[0];
    }

    private static ReadOnlySpan<double> Blended(ReadOnlySpan<double> rows, ReadOnlySpan<double> weights, Span<double> sum)
        => weights.IsEmpty ? sum : Blended(rows[sum.Length..], weights[1..], Added(rows[..sum.Length], weights[0], sum));

    private static Span<double> Added(ReadOnlySpan<double> row, double weight, Span<double> sum) {
        TensorPrimitives.MultiplyAdd(row, weight, sum, sum);
        return sum;
    }

    public static Fin<BezierVolume> Validated(int uDegree, int vDegree, int wDegree, Seq<Vector3D<double>> controls)
        => (Fault.Unless((uDegree, vDegree, wDegree) is ( >= 1, >= 1, >= 1), GeometryReason.Range, (uDegree, vDegree, wDegree)),
            Fault.Unless(controls.Count == ((Int128)uDegree + 1) * (vDegree + 1L) * (wDegree + 1L), GeometryReason.Count, controls.Count))
            .Apply((_, _) => new BezierVolume(uDegree, vDegree, wDegree, controls.Strict())).As();
}

internal sealed record BernsteinBasis(int Degree) {
    private const double SmallestArgument = 1e-300;
    private readonly ImmutableArray<double> _binomials = [.. Enumerable.Range(0, Degree + 1).Select(term => SpecialFunctions.BinomialLn(Degree, term))];
    private readonly ImmutableArray<double> _powers = [.. Generate.LinearRange(0, Degree)];
    private readonly ImmutableArray<double> _rests = [.. Generate.LinearRange(Degree, 0)];
    private readonly ImmutableArray<double> _signs = [.. Enumerable.Range(0, Degree + 2).Select(static term => 1d - (2d * (term & 1)))];
    private readonly ImmutableArray<double> _positive = [.. Enumerable.Repeat(1d, Degree + 1)];

    public bool Equals([NotNullWhen(true)] BernsteinBasis? other) => other?.Degree == Degree;
    public override int GetHashCode() => Degree;

    internal ReadOnlySpan<double> At(double at, Span<double> scratch) {
        Span<double> weights = scratch[..(Degree + 1)];
        TensorPrimitives.Multiply(_powers.AsSpan(), Logarithm(at), weights);
        TensorPrimitives.MultiplyAdd(_rests.AsSpan(), Logarithm(1d - at), weights, weights);
        TensorPrimitives.Add(weights, _binomials.AsSpan(), weights);
        TensorPrimitives.Exp(weights, weights);
        TensorPrimitives.CopySign(weights, at switch { < 0d => _signs.AsSpan()[..weights.Length], > 1d => _signs.AsSpan().Slice(Degree & 1, weights.Length), _ => _positive.AsSpan() }, weights);
        return weights;
    }

    private static double Logarithm(double value) => double.Log(double.Max(double.Abs(value), SmallestArgument));
}
