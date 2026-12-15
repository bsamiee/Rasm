using System.Collections.Generic;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using NetTopologySuite.Algorithm.Locate;
using NetTopologySuite.Geometries;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Densities {
    private const int Corners = 4;

    private static readonly (int From, int To)[][] s_parted = [.. Enumerable.Range(0, 1 << Corners).Select(static shape => Cuts(shape, Corners - 1))];
    private static readonly (int From, int To)[][] s_joined = [.. Enumerable.Range(0, 1 << Corners).Select(static shape => Cuts(shape, 1))];

    private static (int From, int To)[] Cuts(int shape, int turn) {
        bool Inside(int corner) => ((shape >> (corner % Corners)) & 1) is 1;
        return [.. from leaving in Enumerable.Range(0, Corners)
                   where Inside(leaving) && !Inside(leaving + 1)
                   select (leaving, Enumerable.Range(1, Corners - 1).Select(step => (leaving + turn * step) % Corners).First(edge => !Inside(edge) && Inside(edge + 1)))];
    }

    public static Seq<Arranged> Contours(PlotPlane plane, Figure.Field field, Seq<float> thresholds) {
        int width = field.Columns + 2;
        float[] heights = new float[width * (field.Rows + 2)];
        System.Array.Fill(heights, float.NegativeInfinity);
        field.Values.Values.Span.AsSpan2D(field.Rows, field.Columns).CopyTo(new Span2D<float>(heights, field.Rows + 2, width)[1..^1, 1..^1]);
        Vector2 Center(int node) {
            (int row, int column) = Math.DivRem(node, width);
            return new Vector2((column - 0.5f) / field.Columns, (row - 0.5f) / field.Rows);
        }

        return thresholds.Bind(threshold => Ringed(threshold).Map(ring => (Ring: ring, Threshold: threshold)))
            .Map(static (held, index) => new Arranged(new Key.Ordinal((uint)index), held.Ring.Vertices[0], held.Threshold, held.Ring)).Strict();

        Seq<Figure.Path> Ringed(float threshold) {
            long[] edges = [0L, 3L, 2L * width, 1L];
            int Inside(int node) => heights[node] >= threshold ? 1 : 0;
            (int From, int To)[] Cut(int node, int shape)
                => (shape is 5 or 10 && (heights[node] + heights[node + 1] + heights[node + width] + heights[node + width + 1]) / Corners >= threshold ? s_joined : s_parted)[shape];
            SKPoint Crossed(long edge) {
                int low = (int)(edge / 2L);
                int high = low + (long.IsEvenInteger(edge) ? 1 : width);
                return Vector2.Lerp(Center(low), Center(high), (float.IsFinite(heights[low]), float.IsFinite(heights[high])) switch {
                    (false, _) => 1f,
                    (_, false) => 0f,
                    _ => (threshold - heights[low]) / (heights[high] - heights[low]),
                });
            }

            Dictionary<long, long> next = (from node in Enumerable.Range(0, heights.Length - width - 1)
                                           let shape = Inside(node) | (Inside(node + 1) << 1) | (Inside(node + width + 1) << 2) | (Inside(node + width) << 3)
                                           where shape is > 0 and < (1 << Corners) - 1
                                           from cut in Cut(node, shape)
                                           select (From: 2L * node + edges[cut.From], To: 2L * node + edges[cut.To])).ToDictionary(static cut => cut.From, static cut => cut.To);
            (SKPoint[] Ring, Coordinate[] Closed, double Area)[] rings = [.. next.Keys.ToArray()
                .Select(start => toSeq(LanguageExt.List.unfold(start, edge => next.Remove(edge, out long following) ? Some((Crossed(edge), following)) : None)).ToArray())
                .Where(static ring => ring.Length > 0)
                .Select(static ring => (Ring: ring, Closed: (Coordinate[])[.. ring.Append(ring[0]).Select(static at => at.Coordinate)]))
                .Select(static held => (held.Ring, held.Closed, Area: -NetTopologySuite.Algorithm.Area.OfRingSigned(held.Closed)))
                .Where(static held => held.Area is not 0d)];
            (SKPoint[] Ring, IndexedPointInAreaLocator Within)[] outers = [.. rings.Where(static held => held.Area > 0d).OrderBy(static held => held.Area)
                .Select(static held => (held.Ring, new IndexedPointInAreaLocator(GeometryFactory.Default.CreateLinearRing(held.Closed))))];
            ILookup<int, SKPoint[]> holes = rings.Where(static held => held.Area < 0d)
                .ToLookup(held => System.Array.FindIndex(outers, outer => System.Array.Exists(held.Ring, at => outer.Within.Locate(at.Coordinate) is Location.Interior)), static held => held.Ring);
            return toSeq(outers).Map((outer, index) => new Figure.Path(Placed(outer.Ring)) { Closed = true, Holes = toSeq(holes[index]).Map(Placed).Strict() });
        }

        Seq<Vector2> Placed(SKPoint[] ring) => toSeq(plane.Valued([.. ring.DistinctUntilChanged().Select(static at => (Vector2)at)]));
    }

    public static Seq<Arranged> Hexbins(PlotFrame frame, Seq<Vector2> points, Factor radius) {
        (Vector2 origin, Vector2 pair, Vector2 half) = (frame.Box.Location, new Vector2(MathF.Sqrt(3f), 3f) * (float)radius, new Vector2(0.5f));
        Vector2[] corners = [.. Enumerable.Range(0, 6).Select(corner => Arranged.Circled((corner + 0.5f) / 6f, (float)radius))];
        return toSeq(System.Array.ConvertAll(frame.Placed(points), static at => (Vector2)at).Where(static at => Vector2.AllWhereAllBitsSet(Vector2.IsFinite(at))).CountBy(at => Binned(at - origin))).Choose(bin => {
            Vector2 middle = origin + bin.Key * pair;
            return from center in frame.Valued((SKPoint)middle)
                   from outline in frame.Valued(System.Array.ConvertAll(corners, corner => (SKPoint)(middle + corner))).Map(static values => toSeq(values))
                   select new Arranged(new Key.Ordinal(unchecked((ushort)int.CreateSaturating(MathF.Floor(bin.Key.X)) | ((uint)(ushort)int.CreateSaturating(2f * bin.Key.Y) << 16))), center, bin.Value, new Figure.Path(outline) { Closed = true });
        }).Strict();

        Vector2 Binned(Vector2 at) {
            (Vector2 even, Vector2 odd) = (Vector2.Round(at / pair), Vector2.Round(at / pair - half) + half);
            return Vector2.DistanceSquared(at, even * pair) <= Vector2.DistanceSquared(at, odd * pair) ? even : odd;
        }
    }
}
