using Rasm.Geometry.Curves;
using Rasm.Geometry.Fields;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics.LinearAlgebra;

namespace Rasm.Geometry.Splines;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class HomogeneousGrid {
    private readonly Seq<Vector256<double>> _cells;
    public int Rows { get; }
    public int Columns { get; }
    public Matrix<double> this[int component] => Matrix<double>.Build.Dense(Rows, Columns, (row, column) => this[row, column][component]);
    public Vector256<double> this[int row, int column] => _cells.AsSpan().AsSpan2D(Rows, Columns)[row, column];

    public Option<Bounds> Bounds
        => _cells.ForAll(static cell => cell[3] is > 0d and < double.PositiveInfinity && double.IsFinite(cell[0]) && double.IsFinite(cell[1]) && double.IsFinite(cell[2]))
            ? _cells.Map(static cell => new Vector3D<double>(cell[0] / cell[3], cell[1] / cell[3], cell[2] / cell[3])).Strict() switch {
                var points when points.ForAll(static p => p.IsFinite)
                    => Some(Fields.Bounds.FiniteExtent(points)),
                _ => None,
            }
            : None;

    [MethodShape]
    public static Fin<HomogeneousGrid> Validated(Matrix<double> x, Matrix<double> y, Matrix<double> z, Matrix<double> w) {
        Seq<(int Rows, int Columns)> shapes = Seq(x, y, z, w).Map(static component => (component.RowCount, component.ColumnCount)).Strict();
        return from valid in guard<Error>(shapes.Distinct() is [( >= 2, >= 2)], () => new GeometryReason.Shape<Seq<(int, int)>>(shapes)).ToFin()
               from fits in guard<Error>((long)x.RowCount * x.ColumnCount <= System.Array.MaxLength, () => new GeometryReason.Cardinality<Seq<(int, int)>>(shapes)).ToFin()
               select new HomogeneousGrid(toSeq(
                   from row in Enumerable.Range(0, x.RowCount)
                   from column in Enumerable.Range(0, x.ColumnCount)
                   select Vector256.Create(x[row, column], y[row, column], z[row, column], w[row, column])).Strict(), x.RowCount, x.ColumnCount);
    }

    public Vector256<double> Evaluate(double s, double t) {
        using SpanOwner<double> weights = SpanOwner<double>.Allocate(Rows + Columns);
        using SpanOwner<Vector256<double>> scratch = SpanOwner<Vector256<double>>.Allocate(Columns + 1);
        Span<Vector256<double>> acrossU = scratch.Span[..Columns];
        BernsteinBasis.Blend(_cells.AsSpan(), s, weights.Span[..Rows], acrossU);
        BernsteinBasis.Blend(acrossU, t, weights.Span[Rows..], scratch.Span[^1..]);
        return scratch.Span[^1];
    }

    public Option<Vector3D<double>> PointAt(double s, double t) => Point(Evaluate(s, t));

    public Option<(Vector3D<double> Point, Vector3D<double> Du, Vector3D<double> Dv)> SurfaceAt(double s, double t) {
        using SpanOwner<double> weights = SpanOwner<double>.Allocate(2 * (Rows + Columns));
        using SpanOwner<Vector256<double>> scratch = SpanOwner<Vector256<double>>.Allocate(2 * Columns + 3);
        Span<double> u = weights.Span[..Rows];
        Span<double> du = weights.Span.Slice(Rows, Rows);
        Span<double> v = weights.Span.Slice(2 * Rows, Columns);
        Span<double> dv = weights.Span[^Columns..];
        Span<Vector256<double>> acrossU = scratch.Span[..Columns];
        Span<Vector256<double>> acrossDu = scratch.Span.Slice(Columns, Columns);
        Span<Vector256<double>> values = scratch.Span[^3..];
        BernsteinBasis.FillWithDerivative(s, u, du);
        BernsteinBasis.FillWithDerivative(t, v, dv);
        BernsteinBasis.Contract(_cells.AsSpan(), u, acrossU);
        BernsteinBasis.Contract(_cells.AsSpan(), du, acrossDu);
        BernsteinBasis.Contract(acrossU, v, values[..1]);
        BernsteinBasis.Contract(acrossDu, v, values.Slice(1, 1));
        BernsteinBasis.Contract(acrossU, dv, values[^1..]);
        return (Point(values[0]), Cartesian(values[1]), Cartesian(values[2]), values[0][3], values[1][3], values[2][3]) switch {
            ( { IsSome: true } point, var partialU, var partialV, var w, var wu, var wv) =>
                from p in point
                let tangentU = (partialU - wu * p) / w
                let tangentV = (partialV - wv * p) / w
                where tangentU.IsFinite && tangentV.IsFinite
                select (p, tangentU, tangentV),
            _ => None,
        };
    }

    private static Option<Vector3D<double>> Point(Vector256<double> cell)
        => double.IsFinite(cell[3]) && cell[3] is not 0d && (Cartesian(cell) / cell[3]) is { IsFinite: true } point
            ? Some(point)
            : None;

    private static Vector3D<double> Cartesian(Vector256<double> cell) => new(cell[0], cell[1], cell[2]);

    public HomogeneousGrid Bernstein(ParameterSpan u, ParameterSpan v) {
        Vector256<double>[] output = [.. _cells];
        using SpanOwner<Vector256<double>> transposed = SpanOwner<Vector256<double>>.Allocate(Rows * Columns);
        using SpanOwner<double> constantScratch = SpanOwner<double>.Allocate(4 * int.Max(Rows, Columns));
        Span2D<Vector256<double>> upright = new(output, Rows, Columns);
        Span2D<Vector256<double>> flipped = transposed.Span.AsSpan2D(Columns, Rows);
        TransformDegrees(upright, constantScratch.Span[..(4 * Columns)], u, 1, Rows - 1);
        TransposeRange(upright, flipped, 0, Columns);
        TransformDegrees(flipped, constantScratch.Span[..(4 * Rows)], v, 1, Columns - 1);
        TransposeRange(flipped, upright, 0, Rows);
        return new(toSeq(output), Rows, Columns);
    }

    private static void TransformDegrees(Span2D<Vector256<double>> grid, Span<double> constantRow, ParameterSpan span, int start, int count) {
        switch (count) {
            case <= 0:
                return;
            case 1:
                int first = grid.Height - start - 1;
                Span<double> firstRow = MemoryMarshal.Cast<Vector256<double>, double>(grid.GetRowSpan(first));
                firstRow.CopyTo(constantRow);
                Span<double> nextRow = MemoryMarshal.Cast<Vector256<double>, double>(grid.GetRowSpan(first + 1));
                TensorPrimitives.MultiplyAdd(nextRow, span.Start, constantRow, firstRow);
                double inverse = 1d / start;
                TransformPlaces(grid, constantRow, first, span.Start * inverse, span.End * inverse, start, 1, start - 1);
                Span<double> lastRow = MemoryMarshal.Cast<Vector256<double>, double>(grid.GetRowSpan(grid.Height - 1));
                TensorPrimitives.MultiplyAdd(lastRow, span.End, constantRow, lastRow);
                return;
            default:
                int half = count / 2;
                TransformDegrees(grid, constantRow, span, start, half);
                TransformDegrees(grid, constantRow, span, start + half, count - half);
                return;
        }
    }

    private static void TransformPlaces(
        Span2D<Vector256<double>> grid, ReadOnlySpan<double> constantRow, int first,
        double startUnit, double endUnit, int degree, int start, int count) {
        switch (count) {
            case <= 0:
                return;
            case 1:
                Span<double> current = MemoryMarshal.Cast<Vector256<double>, double>(grid.GetRowSpan(first + start));
                ReadOnlySpan<double> following = MemoryMarshal.Cast<Vector256<double>, double>(grid.GetRowSpan(first + start + 1));
                TensorPrimitives.Multiply(current, endUnit * start, current);
                TensorPrimitives.MultiplyAdd(following, startUnit * (degree - start), current, current);
                TensorPrimitives.Add(current, constantRow, current);
                return;
            default:
                int half = count / 2;
                TransformPlaces(grid, constantRow, first, startUnit, endUnit, degree, start, half);
                TransformPlaces(grid, constantRow, first, startUnit, endUnit, degree, start + half, count - half);
                return;
        }
    }

    private static void TransposeRange(ReadOnlySpan2D<Vector256<double>> source, Span2D<Vector256<double>> destination, int start, int count) {
        switch (count) {
            case <= 0:
                return;
            case 1:
                source.GetColumn(start).CopyTo(destination.GetRowSpan(start));
                return;
            default:
                int half = count / 2;
                TransposeRange(source, destination, start, half);
                TransposeRange(source, destination, start + half, count - half);
                return;
        }
    }
}
