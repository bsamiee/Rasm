using System.Diagnostics.CodeAnalysis;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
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
            .Map(_ => new HermiteSpline(stations.Zip(stations.Tail, static (start, end) => new CubicBezier(start.Point, start.Point + start.Out / 3d, end.Point - end.In / 3d, end.Point)).Strict()));

    public static Fin<HermiteSpline> Tcb(Seq<Vector3D<double>> points, double tension, double continuity, double bias, bool closed)
        => (Fault.Unless(points.Count >= 2, GeometryReason.Count, points.Count),
            Fault.Unless(double.IsFinite(tension) && double.IsFinite(continuity) && double.IsFinite(bias), GeometryReason.Range, (tension, continuity, bias)))
            .Apply((_, _) => {
                (double before, double after) = ((1d - tension) * (1d + bias) / 6d, (1d - tension) * (1d - bias) / 6d);
                (double sharp, double smooth) = (1d - continuity, 1d + continuity);
                ImmutableArray<Vector3D<double>> path = closed
                    ? [points[^1], .. points, points[0], points[1]]
                    : [points[0] + (points[0] - points[1]), .. points, points[^1] + (points[^1] - points[^2])];
                return new HermiteSpline(toSeq(Enumerable.Range(1, path.Length - 3).Select(at => {
                    (Vector3D<double> start, Vector3D<double> end, Vector3D<double> chord) = (path[at], path[at + 1], path[at + 1] - path[at]);
                    return new CubicBezier(start, start + smooth * before * (start - path[at - 1]) + sharp * after * chord, end - sharp * before * chord - smooth * after * (path[at + 2] - end), end);
                }).ToArray()));
            }).As();
}

[ValueObject<double>]
[ValidationError<Fault<GeometryReason>>]
public sealed partial class ConicRho {
    [MethodShape]
    public static Fin<ConicRho> Validated(double value) => TryCreate(value, out ConicRho? rho, out Fault<GeometryReason>? fault) ? rho : fault;

    static partial void ValidateFactoryArguments(ref Fault<GeometryReason>? validationError, ref double value)
        => validationError = value is > 0d and < 1d ? null : Fault.Of(GeometryReason.Range, value);
}

public sealed record RationalQuadratic {
    private RationalQuadratic(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, double weight) => (Start, Apex, End, Weight) = (start, apex, end, weight);
    public Vector3D<double> Start { get; }
    public Vector3D<double> Apex { get; }
    public Vector3D<double> End { get; }
    public double Weight { get; }

    public static RationalQuadratic Rho(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, ConicRho rho)
        => new(start, apex, end, (double)rho / (1d - (double)rho));

    public static Fin<RationalQuadratic> Hyperbola(double a, double b, ParameterSpan u)
        => from valid in Fault.Unless((a, b) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity), GeometryReason.Range, (a, b))
           let weight = double.Cosh(u.Length / 2d)
           let start = Branch(a, b, u.Start)
           let apex = Branch(a, b, u.Start + u.Length / 2d) / weight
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
    public Vector256<double> this[int row, int column] => _cells.AsSpan().AsSpan2D(Rows, Columns)[row, column];

    [MethodShape]
    public static Fin<HomogeneousGrid> Validated(Matrix<double> x, Matrix<double> y, Matrix<double> z, Matrix<double> w)
        => from components in Fin.Succ(Seq(x, y, z, w))
           let shapes = components.Map(static component => (component.RowCount, component.ColumnCount))
           from valid in Fault.Unless(shapes.Distinct() is [( >= 2, >= 2)], GeometryReason.Shape, shapes)
           select new HomogeneousGrid(
               toSeq(Enumerable.Range(0, x.RowCount * x.ColumnCount)
                   .Select(cell => int.DivRem(cell, x.ColumnCount))
                   .Select(at => Vector256.Create(x[at.Quotient, at.Remainder], y[at.Quotient, at.Remainder], z[at.Quotient, at.Remainder], w[at.Quotient, at.Remainder])).ToArray()),
               x.RowCount, x.ColumnCount);

    internal HomogeneousGrid Bernstein(ParameterSpan u, ParameterSpan v) {
        Vector256<double>[] net = [.. _cells];
        ParallelHelper.For(0, Columns, new Substitution(net, 1, Columns, Rows - 1, u), int.MaxValue);
        ParallelHelper.For(0, Rows, new Substitution(net, Columns, 1, Columns - 1, v), int.MaxValue);
        return new(toSeq(net), Rows, Columns);
    }

    private Matrix<double> Component(int lane) => Matrix<double>.Build.Dense(Rows, Columns, (row, column) => _cells[row * Columns + column][lane]);

    private readonly struct Substitution(Vector256<double>[] net, int apart, int stride, int top, ParameterSpan span) : IAction {
        public void Invoke(int i) {
            Span<Vector256<double>> line = net.AsSpan(i * apart);
            for (int degree = 1; degree <= top; degree++) {
                int first = top - degree;
                Vector256<double> constant = line[first * stride];
                line[first * stride] = constant + line[(first + 1) * stride] * span.Start;
                for (int place = 1; place < degree; place++)
                    line[(first + place) * stride] = constant + line[(first + place) * stride] * (span.End * place / degree) + line[(first + place + 1) * stride] * (span.Start * (degree - place) / degree);

                line[top * stride] = constant + line[top * stride] * span.End;
            }
        }
    }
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

    [MethodShape]
    public static Fin<BezierVolume> Validated(int uDegree, int vDegree, int wDegree, Seq<Vector3D<double>> controls)
        => (Fault.Unless((uDegree, vDegree, wDegree) is ( >= 1, >= 1, >= 1), GeometryReason.Range, (uDegree, vDegree, wDegree)),
            Fault.Unless(controls.Count == ((Int128)uDegree + 1) * (vDegree + 1L) * (wDegree + 1L), GeometryReason.Count, controls.Count))
            .Apply((_, _) => new BezierVolume(uDegree, vDegree, wDegree, controls.Strict())).As();
}

internal sealed record BernsteinBasis(int Degree) {
    private readonly ImmutableArray<double> _binomials = [.. Enumerable.Range(0, Degree + 1).Select(term => SpecialFunctions.BinomialLn(Degree, term))];
    private readonly ImmutableArray<double> _powers = [.. Generate.LinearRange(0, Degree)];
    private readonly ImmutableArray<double> _rests = [.. Generate.LinearRange(Degree, 0)];
    private readonly ImmutableArray<double> _signs = [.. Enumerable.Range(0, Degree + 2).Select(static term => 1d - 2d * (term & 1))];
    private readonly ImmutableArray<double> _positive = [.. Enumerable.Repeat(1d, Degree + 1)];

    public bool Equals([NotNullWhen(true)] BernsteinBasis? other) => other?.Degree == Degree;
    public override int GetHashCode() => Degree;

    internal ReadOnlySpan<double> At(double at, Span<double> scratch) {
        Span<double> weights = scratch[..(Degree + 1)];
        TensorPrimitives.MultiplyAdd(_powers.AsSpan(), Logarithm(at), _binomials.AsSpan(), weights);
        TensorPrimitives.MultiplyAdd(_rests.AsSpan(), Logarithm(1d - at), weights, weights);
        TensorPrimitives.Exp(weights, weights);
        TensorPrimitives.CopySign(weights, at switch { < 0d => _signs.AsSpan()[..weights.Length], > 1d => _signs.AsSpan().Slice(Degree & 1, weights.Length), _ => _positive.AsSpan() }, weights);
        return weights;
    }

    private static double Logarithm(double value) => double.Log(double.Max(double.Abs(value), 1e-300));
}
