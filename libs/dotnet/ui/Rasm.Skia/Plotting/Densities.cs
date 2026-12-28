using System.Numerics;
using CommunityToolkit.HighPerformance;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.Polygonize;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using SkiaSharp;

namespace Rasm.Skia.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed class Contours(PlotPlane plane, Figure.Field field) {
    private const int Corners = 4;

    private static readonly (int From, int To)[][] s_parted = [.. Enumerable.Range(0, 1 << Corners).Select(static shape => Cuts(shape, Corners - 1))];
    private static readonly (int From, int To)[][] s_joined = [.. Enumerable.Range(0, 1 << Corners).Select(static shape => Cuts(shape, 1))];

    private readonly Figure.Field _field = field;
    private readonly int _width = field.Columns + 2;
    private readonly float[] _heights = Padded(field);
    private readonly float[] _rowHigh = RowHigh(field);

    private static (int From, int To)[] Cuts(int shape, int turn)
        => [.. from leaving in Enumerable.Range(0, Corners)
               where Corner(shape, leaving) && !Corner(shape, leaving + 1)
               select (leaving, Enumerable.Range(1, Corners - 1).Select(step => (leaving + turn * step) % Corners).First(edge => !Corner(shape, edge) && Corner(shape, edge + 1)))];

    private static bool Corner(int shape, int corner) => ((shape >> (corner % Corners)) & 1) is 1;

    private static float[] Padded(Figure.Field field) {
        float[] heights = new float[(field.Columns + 2) * (field.Rows + 2)];
        System.Array.Fill(heights, float.NegativeInfinity);
        field.Values.Values.Span.AsSpan2D(field.Rows, field.Columns).CopyTo(new Span2D<float>(heights, field.Rows + 2, field.Columns + 2)[1..^1, 1..^1]);
        return heights;
    }

    private static float[] RowHigh(Figure.Field field) {
        float[] strip = [.. Enumerable.Range(0, field.Rows).Select(row => Reach.Of(field.Values.Items.AsSpan(row * field.Columns, field.Columns)).High)];
        return [.. Enumerable.Range(0, field.Rows + 1).Select(row => float.Max(
            row > 0 ? strip[row - 1] : float.NegativeInfinity,
            row < field.Rows ? strip[row] : float.NegativeInfinity))];
    }

    internal Seq<(Figure.Path Path, float Threshold)> Islands(float threshold)
        => Some(threshold).Filter(float.IsFinite).Map(level => {
            Polygonizer polygons = new(extractOnlyPolygonal: true);
            GeometryFactory geometry = GeometryFactory.Default;
            polygons.Add([.. from row in Enumerable.Range(0, _field.Rows + 1)
                          where _rowHigh[row] >= level
                          from column in Enumerable.Range(0, _field.Columns + 1)
                          let node = row * _width + column
                          let shape = Inside(node, level) | (Inside(node + 1, level) << 1)
                              | (Inside(node + _width + 1, level) << 2) | (Inside(node + _width, level) << 3)
                          where shape is > 0 and < 15
                          from cut in Cut(node, shape, level)
                          let start = Crossed(node, cut.From, level)
                          let end = Crossed(node, cut.To, level)
                          where start != end
                          select geometry.CreateLineString([new(start.X, start.Y), new(end.X, end.Y)])]);
            return toSeq(polygons.GetPolygons().OrderBy(static polygon => polygon.Area)).Bind(static polygon => polygon.Paths)
                .Map(path => (path with { Vertices = Placed(path.Vertices), Holes = path.Holes.Map(Placed).Strict() }, level));
        }).IfNone([]);

    private int Inside(int node, float threshold) => float.IsFinite(_heights[node]) && _heights[node] >= threshold ? 1 : 0;

    private (int From, int To)[] Cut(int node, int shape, double threshold) {
        return (shape is 5 or 10 && Joins() ? s_joined : s_parted)[shape];

        bool Joins() {
            double primary = (_heights[node] - threshold) * (_heights[node + _width + 1] - threshold);
            double secondary = (_heights[node + 1] - threshold) * (_heights[node + _width] - threshold);
            return double.IsFinite(primary) && double.IsFinite(secondary) && (shape is 5 ? primary >= secondary : secondary >= primary);
        }
    }

    private SKPoint Crossed(int node, int edge, float threshold) {
        int offset = edge switch { 1 => 1, 2 => _width, _ => 0 };
        int low = node + offset;
        int high = low + (int.IsEvenInteger(edge) ? 1 : _width);
        (double left, double right) = (_heights[low], _heights[high]);
        float share = double.IsFinite(left) && double.IsFinite(right) ? (float)((threshold - left) / (right - left)) : 0.5f;
        return Vector2.Lerp(Center(low), Center(high), share);
    }

    private Vector2 Center(int node) => new((node % _width - 0.5f) / _field.Columns, (node / _width - 0.5f) / _field.Rows);

    private Seq<Vector2> Placed(Seq<Vector2> ring) => plane.Valued([.. ring]);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Densities {
    private static readonly Vector2 s_half = new(0.5f);

    public static Seq<Arranged> Contours(PlotPlane plane, Figure.Field field, Seq<float> thresholds)
        => thresholds.Bind(new Contours(plane, field).Islands).Map(static (held, index) =>
            new Arranged(new Key.Ordinal((uint)index), held.Path.Vertices[0], held.Threshold, held.Path)).Strict();

    public static Seq<Arranged> Hexbins(PlotFrame frame, Seq<Vector2> points, Factor radius) {
        Vector2 origin = frame.Box.Location;
        Vector2 pitch = new Vector2(MathF.Sqrt(3f), 3f) * (float)radius;
        Seq<Vector2> corners = toSeq(Enumerable.Range(0, 6).Select(corner => Arranged.Circled((corner + 0.5f) / 6f, (float)radius))).Strict();
        return toSeq(frame.Placed(points).Select(static (at, index) => (At: (Vector2)at, Index: index)).Where(static held => Figure.Placeable(held.At))
            .GroupBy(held => Binned(held.At - origin, pitch), static held => held.Index))
            .Map(bin => (Bin: bin.Key, Sources: toSeq(bin).Strict(), Middle: origin + bin.Key * pitch))
            .Choose(held => Arranged.Outlined(
                frame,
                new Key.Path([
                    new Key.Ordinal(unchecked((uint)int.CreateSaturating(MathF.Floor(held.Bin.X)))),
                    new Key.Ordinal(unchecked((uint)int.CreateSaturating(2f * held.Bin.Y))),
                ]),
                held.Sources.Count,
                (SKPoint)held.Middle,
                new Figure.Path(corners.Map(corner => held.Middle + corner)) { Closed = true }).Map(cell => cell with { Sources = held.Sources }))
            .Strict();
    }

    private static Vector2 Binned(Vector2 at, Vector2 pitch)
        => (Even: Vector2.Round(at / pitch), Odd: Vector2.Round(at / pitch - s_half) + s_half) switch {
            (var even, var odd) when Vector2.DistanceSquared(at, even * pitch) <= Vector2.DistanceSquared(at, odd * pitch) => even,
            (_, var odd) => odd,
        };
}
