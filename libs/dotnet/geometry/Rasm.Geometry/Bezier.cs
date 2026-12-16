using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Enumerables;
using MathNet.Numerics.Distributions;
using MathNet.Numerics.LinearAlgebra;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class HermiteSpline {
    public Seq<(Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End)> Spans { get; }

    public static Fin<HermiteSpline> Through(Seq<(Vector3D<double> Point, Vector3D<double> In, Vector3D<double> Out)> stations)
        => from count in guard<Error>(stations.Count >= 2, () => new GeometryError.Cardinality<int>(stations.Count)).ToFin()
           let spans = stations.Zip(stations.Tail, static (start, end) =>
               (Start: start.Point, StartControl: start.Point + start.Out / 3d, EndControl: end.Point - end.In / 3d, End: end.Point)).Strict()
           from finite in spans.Map(static (span, index) => guard<Error>(
               span.Start.IsFinite && span.StartControl.IsFinite && span.EndControl.IsFinite && span.End.IsFinite,
                   () => new GeometryError.Range<(Vector3D<double>, Vector3D<double>, Vector3D<double>, Vector3D<double>)>(span, index)).ToFin()).Traverse(identity).As()
           select new HermiteSpline(spans);

    public static Fin<HermiteSpline> Tcb(Seq<Vector3D<double>> points, double tension, double continuity, double bias,
        Option<(Vector3D<double> Before, Vector3D<double> After)> neighbors = default)
        => from valid in (guard<Error>(points.Count >= 2, () => new GeometryError.Cardinality<int>(points.Count)).ToFin(),
                guard<Error>(double.IsFinite(tension) && double.IsFinite(continuity) && double.IsFinite(bias),
                    () => new GeometryError.Range<(double, double, double)>((tension, continuity, bias))).ToFin())
               .Apply(static (_, _) => unit).As()
           let ends = neighbors.IfNone(() => (points[0] - points[^1]).IsNonZero
               ? (points[0] + (points[0] - points[1]), points[^1] + (points[^1] - points[^2]))
               : (points[^2], points[1]))
           let before = (1d - tension) * (1d + bias) / 2d
           let after = (1d - tension) * (1d - bias) / 2d
           let chords = ends.Before.Cons(points).Zip(points.Add(ends.After), static (a, b) => b - a).Strict()
           let tangents = chords.Zip(chords.Tail, (left, right) =>
               (In: (1d - continuity) * before * left + (1d + continuity) * after * right,
                Out: (1d + continuity) * before * left + (1d - continuity) * after * right))
           from spline in Through(points.Zip(tangents, static (point, tangent) => (point, tangent.In, tangent.Out)))
           select spline;
}

[ValueObject<double>]
[ValidationError<GeometryError>]
public sealed partial class ConicRho {
    [MethodShape]
    public static Fin<ConicRho> Validated(double value) => TryCreate(value, out ConicRho? rho, out GeometryError? fault) ? rho : fault;

    static partial void ValidateFactoryArguments(ref GeometryError? validationError, ref double value)
        => validationError = value is > 0d and < 1d ? null : new GeometryError.Range<double>(value);
}

public sealed record RationalQuadratic {
    private RationalQuadratic(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, double weight) => (Start, Apex, End, Weight) = (start, apex, end, weight);
    public Vector3D<double> Start { get; }
    public Vector3D<double> Apex { get; }
    public Vector3D<double> End { get; }
    public double Weight { get; }

    public static Fin<RationalQuadratic> Rho(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, ConicRho rho)
        => guard<Error>(start.IsFinite && apex.IsFinite && end.IsFinite,
                () => new GeometryError.Range<(Vector3D<double>, Vector3D<double>, Vector3D<double>)>((start, apex, end))).ToFin()
            .Map(_ => new RationalQuadratic(start, apex, end, (double)rho / (1d - (double)rho)));

    public static Fin<RationalQuadratic> Hyperbola(double a, double b, ParameterSpan u)
        => from valid in guard<Error>((a, b) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity),
            () => new GeometryError.Range<(double, double)>((a, b))).ToFin()
           let weight = double.Cosh(u.Length / 2d)
           let start = Branch(a, b, u.Start)
           let apex = Branch(a, b, u.Start + u.Length / 2d) / weight
           let end = Branch(a, b, u.End)
           from finite in guard<Error>(double.IsFinite(weight) && start.IsFinite && apex.IsFinite && end.IsFinite,
               () => new GeometryError.Range<(double, double, ParameterSpan)>((a, b, u))).ToFin()
           select new RationalQuadratic(start, apex, end, weight);

    private static Vector3D<double> Branch(double a, double b, double t) => new(a * double.Cosh(t), b * double.Sinh(t), 0d);
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class HomogeneousGrid {
    private readonly Seq<Vector256<double>> _cells;
    public int Rows { get; }
    public int Columns { get; }
    public Matrix<double> this[int component] => Matrix<double>.Build.Dense(Rows, Columns, (row, column) => this[row, column][component]);
    public Vector256<double> this[int row, int column] => _cells.AsSpan().AsSpan2D(Rows, Columns)[row, column];

    [MethodShape]
    public static Fin<HomogeneousGrid> Validated(Matrix<double> x, Matrix<double> y, Matrix<double> z, Matrix<double> w) {
        Seq<(int Rows, int Columns)> shapes = Seq(x, y, z, w).Map(static component => (component.RowCount, component.ColumnCount)).Strict();
        return from valid in guard<Error>(shapes.Distinct() is [( >= 2, >= 2)], () => new GeometryError.Shape<Seq<(int, int)>>(shapes)).ToFin()
               from fits in guard<Error>((long)x.RowCount * x.ColumnCount <= System.Array.MaxLength, () => new GeometryError.Cardinality<Seq<(int, int)>>(shapes)).ToFin()
               select new HomogeneousGrid(toSeq(
                   from row in Enumerable.Range(0, x.RowCount)
                   from column in Enumerable.Range(0, x.ColumnCount)
                   select Vector256.Create(x[row, column], y[row, column], z[row, column], w[row, column])).Strict(), x.RowCount, x.ColumnCount);
    }

    public HomogeneousGrid Bernstein(ParameterSpan u, ParameterSpan v) {
        Vector256<double>[] net = [.. _cells];
        toSeq(Range(0, Columns)).Iter(column => Substitute(net.AsSpan().AsSpan2D(Rows, Columns).GetColumn(column), u));
        toSeq(Range(0, Rows)).Iter(row => Substitute(net.AsSpan().AsSpan2D(Rows, Columns).GetRow(row), v));
        return new(toSeq(net), Rows, Columns);
    }

    private static void Substitute(RefEnumerable<Vector256<double>> line, ParameterSpan span) {
        for (int degree = 1; degree < line.Length; degree++) {
            int first = line.Length - degree - 1;
            Vector256<double> constant = line[first];
            line[first] = constant + line[first + 1] * span.Start;
            for (int place = 1; place < degree; place++)
                line[first + place] = constant + line[first + place] * (span.End * (place / (double)degree)) + line[first + place + 1] * (span.Start * ((degree - place) / (double)degree));

            line[^1] = constant + line[^1] * span.End;
        }
    }
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class BezierVolume {
    public int UDegree { get; }
    public int VDegree { get; }
    public int WDegree { get; }
    public Seq<Vector3D<double>> Controls { get; }

    public Vector3D<double> this[int u, int v, int w]
        => Controls.AsSpan().AsSpan2D(WDegree + 1, (VDegree + 1) * (UDegree + 1)).GetRowSpan(w).AsSpan2D(VDegree + 1, UDegree + 1)[v, u];

    public Vector3D<double> At(Vector3D<double> uvw) {
        int line = UDegree + 1;
        int sheet = line * (VDegree + 1);
        using SpanOwner<Vector3D<double>> scratch = SpanOwner<Vector3D<double>>.Allocate(sheet + line + 1, AllocationMode.Clear);
        ReadOnlySpan<Vector3D<double>> acrossW = Blended(Controls.AsSpan(), uvw.Z, scratch.Span[..sheet]);
        ReadOnlySpan<Vector3D<double>> acrossV = Blended(acrossW, uvw.Y, scratch.Span.Slice(sheet, line));
        return Blended(acrossV, uvw.X, scratch.Span[^1..])[0];
    }

    [MethodShape]
    public static Fin<BezierVolume> Validated(int uDegree, int vDegree, int wDegree, Seq<Vector3D<double>> controls)
        => (guard<Error>((uDegree, vDegree, wDegree) is ( >= 1, >= 1, >= 1), () => new GeometryError.Range<(int, int, int)>((uDegree, vDegree, wDegree))).ToFin(),
            guard<Error>(controls.Count == ((Int128)uDegree + 1) * (vDegree + 1L) * (wDegree + 1L), () => new GeometryError.Cardinality<int>(controls.Count)).ToFin(),
            guard<Error>(controls.ForAll(static point => point.IsFinite), () => new GeometryError.Range<Seq<Vector3D<double>>>(controls)).ToFin())
            .Apply((_, _, _) => new BezierVolume(uDegree, vDegree, wDegree, controls.Strict())).As();

    private static ReadOnlySpan<Vector3D<double>> Blended(ReadOnlySpan<Vector3D<double>> values, double t, Span<Vector3D<double>> destination) {
        ReadOnlySpan2D<Vector3D<double>> rows = values.AsSpan2D(values.Length / destination.Length, destination.Length);
        Span<double> sum = MemoryMarshal.Cast<Vector3D<double>, double>(destination);
        int degree = rows.Height - 1;
        double outside = double.Max(-t, t - 1d);
        double mass = 1d + 2d * double.Max(outside, 0d);
        double logScale = degree * double.Log(mass);
        double probability = outside / mass;
        int last = t is 0d ? 0 : degree;
        for (int i = t is 1d ? degree : 0; i <= last; i++) {
            int negative = t < 0d ? i : degree - i;
            double weight = outside switch {
                <= 0d => Binomial.PMF(t, degree, i),
                _ when double.IsFinite(probability) => double.CopySign(double.Exp(Binomial.PMFLn(probability, degree, negative) + logScale), int.IsEvenInteger(negative) ? 1d : -1d),
                _ => double.NaN,
            };
            TensorPrimitives.MultiplyAdd(MemoryMarshal.Cast<Vector3D<double>, double>(rows.GetRowSpan(i)), weight, sum, sum);
        }

        return destination;
    }
}
