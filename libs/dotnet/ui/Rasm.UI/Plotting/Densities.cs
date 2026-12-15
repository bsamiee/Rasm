using System.Numerics;
using CommunityToolkit.HighPerformance;
using NetTopologySuite.Algorithm.Locate;
using NetTopologySuite.Geometries;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

file sealed class Relief(PlotPlane plane, Figure.Field field) {
    private const int Corners = 4;

    private static readonly (int From, int To)[][] s_parted = [.. Enumerable.Range(0, 1 << Corners).Select(static shape => Cuts(shape, Corners - 1))];
    private static readonly (int From, int To)[][] s_joined = [.. Enumerable.Range(0, 1 << Corners).Select(static shape => Cuts(shape, 1))];

    private readonly Figure.Field _field = field;
    private readonly int _width = field.Columns + 2;
    private readonly float[] _heights = Padded(field);
    private readonly long[] _edges = [0L, 3L, 2L * (field.Columns + 2), 1L];

    internal Seq<(Figure.Path Path, float Threshold)> Islands(float threshold) {
        Seq<(long From, long To)> cuts = toSeq(from node in Enumerable.Range(0, _heights.Length - _width - 1)
                                               let shape = Inside(node, threshold) | (Inside(node + 1, threshold) << 1) | (Inside(node + _width + 1, threshold) << 2) | (Inside(node + _width, threshold) << 3)
                                               where shape is > 0 and < (1 << Corners) - 1
                                               from cut in Cut(node, shape, threshold)
                                               select (From: 2L * node + _edges[cut.From], To: 2L * node + _edges[cut.To])).Strict();
        HashMap<long, long> next = toHashMap(cuts);
        (SKPoint[] Ring, Coordinate[] Closed, double Area)[] rings = [.. cuts
            .Fold((Seen: HashSet<long>(), Rings: Seq<Seq<long>>()), (held, cut) => held.Seen.Contains(cut.From) ? held : Traced(held, cut.From, next))
            .Rings
            .Map(ring => ring.Map(edge => Crossed(edge, threshold)).ToArray())
            .Map(static ring => (Ring: ring, Closed: (Coordinate[])[.. ring.Append(ring[0]).Select(static at => at.Coordinate)]))
            .Map(static held => (held.Ring, held.Closed, Area: -NetTopologySuite.Algorithm.Area.OfRingSigned(held.Closed)))
            .Filter(static held => held.Area is not 0d)];
        (SKPoint[] Ring, IndexedPointInAreaLocator Within)[] outers = [.. rings.Where(static held => held.Area > 0d).OrderBy(static held => held.Area)
            .Select(static held => (held.Ring, new IndexedPointInAreaLocator(GeometryFactory.Default.CreateLinearRing(held.Closed))))];
        ILookup<int, SKPoint[]> holes = rings.Where(static held => held.Area < 0d)
            .ToLookup(held => System.Array.FindIndex(outers, outer => System.Array.Exists(held.Ring, at => outer.Within.Locate(at.Coordinate) is Location.Interior)), static held => held.Ring);
        return toSeq(outers).Map((outer, index) => (Path: new Figure.Path(Placed(outer.Ring)) { Closed = true, Holes = toSeq(holes[index]).Map(Placed).Strict() }, Threshold: threshold));
    }

    private static (HashSet<long> Seen, Seq<Seq<long>> Rings) Traced((HashSet<long> Seen, Seq<Seq<long>> Rings) held, long start, HashMap<long, long> next) {
        Seq<long> ring = toSeq(LanguageExt.List.unfold(start, edge => next.Find(edge).Filter(following => following != start && !held.Seen.Contains(following)))).Strict();
        return (held.Seen.TryAddRange(ring), held.Rings.Add(ring));
    }

    private static float[] Padded(Figure.Field field) {
        float[] heights = new float[(field.Columns + 2) * (field.Rows + 2)];
        System.Array.Fill(heights, float.NegativeInfinity);
        field.Values.Values.Span.AsSpan2D(field.Rows, field.Columns).CopyTo(new Span2D<float>(heights, field.Rows + 2, field.Columns + 2)[1..^1, 1..^1]);
        return heights;
    }

    private static (int From, int To)[] Cuts(int shape, int turn)
        => [.. from leaving in Enumerable.Range(0, Corners)
               where Corner(shape, leaving) && !Corner(shape, leaving + 1)
               select (leaving, Enumerable.Range(1, Corners - 1).Select(step => (leaving + turn * step) % Corners).First(edge => !Corner(shape, edge) && Corner(shape, edge + 1)))];

    private static bool Corner(int shape, int corner) => ((shape >> (corner % Corners)) & 1) is 1;

    private int Inside(int node, float threshold) => _heights[node] >= threshold ? 1 : 0;

    private (int From, int To)[] Cut(int node, int shape, float threshold)
        => (shape is 5 or 10 && (_heights[node] + _heights[node + 1] + _heights[node + _width] + _heights[node + _width + 1]) / Corners >= threshold ? s_joined : s_parted)[shape];

    private SKPoint Crossed(long edge, float threshold) {
        int low = (int)(edge / 2L);
        int high = low + (long.IsEvenInteger(edge) ? 1 : _width);
        return Vector2.Lerp(Center(low), Center(high), (float.IsFinite(_heights[low]), float.IsFinite(_heights[high])) switch {
            (false, _) => 1f,
            (_, false) => 0f,
            _ => (threshold - _heights[low]) / (_heights[high] - _heights[low]),
        });
    }

    private Vector2 Center(int node) => new(((node % _width) - 0.5f) / _field.Columns, ((node / _width) - 0.5f) / _field.Rows);

    private Seq<Vector2> Placed(SKPoint[] ring) => toSeq(plane.Valued([.. ring.DistinctUntilChanged().Select(static at => (Vector2)at)]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Densities {
    private static readonly Vector2 s_half = new(0.5f);

    public static Seq<Arranged> Contours(PlotPlane plane, Figure.Field field, Seq<float> thresholds)
        => thresholds.Bind(new Relief(plane, field).Islands).Map(static (held, index) => new Arranged(new Key.Ordinal((uint)index), held.Path.Vertices[0], held.Threshold, held.Path)).Strict();

    public static Seq<Arranged> Hexbins(PlotFrame frame, Seq<Vector2> points, Factor radius) {
        Vector2 origin = frame.Box.Location;
        Vector2 pitch = new Vector2(MathF.Sqrt(3f), 3f) * (float)radius;
        Vector2[] corners = [.. Enumerable.Range(0, 6).Select(corner => Arranged.Circled((corner + 0.5f) / 6f, (float)radius))];
        return toSeq(frame.Placed(points).Select(static at => (Vector2)at).Where(static at => Vector2.AllWhereAllBitsSet(Vector2.IsFinite(at))).CountBy(at => Binned(at - origin, pitch)))
            .Map(bin => (Bin: bin.Key, Count: bin.Value, Middle: origin + bin.Key * pitch))
            .Choose(held =>
                from center in frame.Valued((SKPoint)held.Middle)
                from outline in frame.Valued(System.Array.ConvertAll(corners, corner => (SKPoint)(held.Middle + corner)))
                select new Arranged(
                    new Key.Ordinal(unchecked((ushort)int.CreateSaturating(MathF.Floor(held.Bin.X)) | ((uint)(ushort)int.CreateSaturating(2f * held.Bin.Y) << 16))),
                    center,
                    held.Count,
                    new Figure.Path(toSeq(outline)) { Closed = true }))
            .Strict();
    }

    private static Vector2 Binned(Vector2 at, Vector2 pitch)
        => (Even: Vector2.Round(at / pitch), Odd: Vector2.Round(at / pitch - s_half) + s_half) switch {
            (var even, var odd) when Vector2.DistanceSquared(at, even * pitch) <= Vector2.DistanceSquared(at, odd * pitch) => even,
            (_, var odd) => odd,
        };
}
