using System.Collections.Generic;
using System.Collections.Immutable;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using MathNet.Numerics.Random;
using NetTopologySuite.Geometries;
using NetTopologySuite.Triangulate;
using QuikGraph;
using QuikGraph.Algorithms;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Hierarchy {
    private Hierarchy(Key key, float weight, Seq<Hierarchy> members) => (Key, Weight, Members) = (key, weight, members);

    public Key Key { get; }
    public float Weight { get; }
    public Seq<Hierarchy> Members { get; }

    public static Fin<Hierarchy> Leaf(Key key, float weight) => Fault.Unless(float.IsFinite(weight) && weight >= 0f, UIReason.Range, weight).Map(_ => new Hierarchy(key, weight, []));

    public static Hierarchy Group(Key key, Seq<Hierarchy> members) => new(key, members.Sum(static member => member.Weight), members);
}

public sealed record Flow {
    private Flow(Key key, Key source, Key target, float weight) => (Key, Source, Target, Weight) = (key, source, target, weight);

    public Key Key { get; }
    public Key Source { get; }
    public Key Target { get; }
    public float Weight { get; }

    public static Fin<Flow> Validated(Key key, Key source, Key target, float weight)
        => Fault.Unless(float.IsFinite(weight) && weight >= 0f && source != target, UIReason.Range, (source, target, weight)).Map(_ => new Flow(key, source, target, weight));
}

public sealed record Arranged(Key Key, Vector2 At, float Weight, Figure Figure);

public sealed record Network(Seq<Arranged> Nodes, Seq<Arranged> Links) {
    public Option<Figure.Path> Hull { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Arrangements {

    // --- [GEOMETRY]

    extension(Geometry geometry) {
        public Seq<Figure.Path> Paths
            => geometry switch {
                Polygon polygon => [new Figure.Path(polygon.ExteriorRing.Vertices) { Closed = true, Holes = toSeq(polygon.InteriorRings).Map(static ring => ring.Vertices) }],
                LineString line => [new Figure.Path(line.Vertices) { Closed = line.IsClosed }],
                GeometryCollection collection => toSeq(collection.Geometries).Bind(static member => member.Paths),
                _ => [],
            };
    }

    extension(LineString line) {
        internal Seq<Vector2> Vertices => toSeq(line.IsClosed ? line.Coordinates[..^1] : line.Coordinates).Map(static at => new Vector2((float)at.X, (float)at.Y));
    }

    extension(Coordinate at) {
        internal SKPoint Point => new((float)at.X, (float)at.Y);
    }

    extension(SKPoint at) {
        internal Coordinate Coordinate => new(at.X, at.Y);
    }

    // --- [HIERARCHIES]

    public static Fin<Seq<Arranged>> Treemap(PlotFrame frame, Hierarchy root, float inner = 0f, float outer = 0f)
        => Fault.Unless(float.IsFinite(inner) && float.IsFinite(outer) && inner >= 0f && outer >= 0f, UIReason.Range, (inner, outer)).Map(_ => {
            float half = inner / 2f;
            return toSeq(SuperEnumerable.TraverseDepthFirst((Node: root, Rect: frame.Box), held =>
                Squarified([.. held.Node.Members.Filter(static member => member.Weight > 0f).OrderByDescending(static member => member.Weight)], Deflated(held.Rect, outer - half))
                    .Map(section => (section.Node, Rect: Deflated(section.Rect, half)))))
                .Choose(held => Rectangle(frame, held.Node.Key, held.Node.Weight, held.Rect));
        });

    public static Network Tree(PlotFrame frame, Hierarchy root) {
        Branch trunk = Branch.Of(root);
        SKRect box = frame.Box;
        (float low, float high, int deepest) = (trunk.Contour.Min(static depth => depth.Left), trunk.Contour.Max(static depth => depth.Right), trunk.Contour.Count - 1);
        SKPoint Placed(Vector2 at) => new(box.Left + ((high > low ? (at.X - low) / (high - low) : 0.5f) * box.Width), box.Top + ((deepest > 0 ? at.Y / deepest : 0f) * box.Height));
        Seq<(Hierarchy Node, Vector2 At, Option<Vector2> From)> spots = toSeq(SuperEnumerable.TraverseDepthFirst((Branch: trunk, At: Vector2.Zero, From: Option<Vector2>.None), static held =>
            held.Branch.Members.Map(member => (member.Branch, held.At + new Vector2(member.Offset, 1f), Some(held.At))))).Map(static held => (held.Branch.Node, held.At, held.From)).Strict();
        return new Network(
            spots.Choose(spot => frame.Valued(Placed(spot.At)).Map(at => new Arranged(spot.Node.Key, at, spot.Node.Weight, new Figure.Points([at])))),
            spots.Choose(spot => spot.From.Bind(from => Unframed(frame, [Placed(from), Placed(spot.At)]))
                .Map(link => new Arranged(spot.Node.Key, link[1], spot.Node.Weight, new Figure.Path(link) { Interpolation = Interpolation.BumpY }))));
    }

    private sealed record Branch(Hierarchy Node, Seq<(Branch Branch, float Offset)> Members, Seq<(float Left, float Right)> Contour) {
        internal static Branch Of(Hierarchy node) {
            (Seq<(Branch Branch, float Offset)> members, Seq<(float Left, float Right)> contour) = node.Members.Map(Of).Fold(
                (Members: Seq<(Branch Branch, float Offset)>(), Contour: Seq<(float Left, float Right)>()),
                static (held, branch) => held.Contour.Zip(branch.Contour, static (one, two) => one.Right - two.Left + 1f).DefaultIfEmpty(0f).Max() switch {
                    var offset => (held.Members.Add((branch, offset)), Joined(held.Contour, branch.Contour.Map(depth => (Left: depth.Left + offset, Right: depth.Right + offset)).Strict())),
                });
            float shift = -members.Last.Map(static last => last.Offset).IfNone(0f) / 2f;
            return new Branch(node, members.Map(member => (member.Branch, member.Offset + shift)).Strict(), (Left: 0f, Right: 0f).Cons(contour.Map(depth => (Left: depth.Left + shift, Right: depth.Right + shift))).Strict());
        }

        private static Seq<(float Left, float Right)> Joined(Seq<(float Left, float Right)> one, Seq<(float Left, float Right)> two)
            => (toSeq(one.Zip(two, static (left, right) => (Left: float.Min(left.Left, right.Left), Right: float.Max(left.Right, right.Right)))) + one.Skip(two.Count) + two.Skip(one.Count)).Strict();
    }

    private static Seq<(Hierarchy Node, SKRect Rect)> Squarified(Hierarchy[] items, SKRect rect) {
        double scale = (double)rect.Width * rect.Height / items.Sum(static item => (double)item.Weight);
        double[] sums = [.. SuperEnumerable.Scan(items, 0d, (sum, item) => sum + (item.Weight * scale))];
        double Area(int from, int count) => sums[from + count] - sums[from];
        return toSeq(LanguageExt.List.unfold((Start: 0, Space: rect), held =>
            from space in Some(held.Space)
            where held.Start < items.Length && space.Width > 0f && space.Height > 0f
            let along = space.Width >= space.Height ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical
            let side = (double)along.Cross.Of(space.Size)
            let worst = fun((int count) => (Sum: Area(held.Start, count), Side: side * side) switch {
                var (sum, square) => double.Max(square * Area(held.Start, 1) / (sum * sum), sum * sum / (square * Area(held.Start + count - 1, 1))),
            })
            let taken = Enumerable.Range(1, items.Length - held.Start).TakeWhile(count => count is 1 || worst(count) <= worst(count - 1)).Last()
            let thickness = Area(held.Start, taken) / side
            let strip = along.Spanned(space, along.Of(space.Location), (float)thickness)
            select (toSeq(Enumerable.Range(0, taken)).Map(index => (items[held.Start + index], along.Cross.Spanned(strip, along.Cross.Of(space.Location) + (float)(Area(held.Start, index) / thickness), (float)(Area(held.Start + index, 1) / thickness)))),
                (held.Start + taken, along.Spanned(space, along.Of(space.Location) + (float)thickness, along.Of(space.Size) - (float)thickness))))).Flatten();
    }

    private static SKRect Deflated(SKRect rect, float by)
        => SKRect.Inflate(rect, -by, -by) switch { var inset => new SKRect(float.Min(inset.Left, rect.MidX), float.Min(inset.Top, rect.MidY), float.Max(inset.Right, rect.MidX), float.Max(inset.Bottom, rect.MidY)) };

    // --- [FLOWS]

    private const int Relaxations = 6;

    public static Fin<Network> Sankey(PlotFrame frame, Seq<Flow> flows, Fraction width, Fraction gap) {
        BidirectionalGraph<Key, TaggedEdge<Key, Flow>> graph = flows.Map(static flow => new TaggedEdge<Key, Flow>(flow.Source, flow.Target, flow)).ToBidirectionalGraph<Key, TaggedEdge<Key, Flow>>();
        return flows.IsEmpty
            ? new Network([], [])
            : (Fault.Unless(graph.IsDirectedAcyclicGraph(), UIReason.Order, flows.Count), Fault.Unless(toHashSet(flows.Map(static flow => flow.Key)).Count == flows.Count, UIReason.Repeated, flows.Count))
                .Apply(static (_, _) => unit).As().Map(_ => Ranked(frame, flows, Station.Columns(graph), (float)width, (float)gap));
    }

    private static Network Ranked(PlotFrame frame, Seq<Flow> flows, Station[][] columns, float width, float gap) {
        SKRect box = frame.Box;
        (float node, float spacing) = (width * box.Width / columns.Length, gap * box.Height / float.Max(1f, columns.Max(static column => column.Length) - 1));
        (float left, float stride) = columns.Length is 1 ? (box.Left + ((box.Width - node) / 2f), 0f) : (box.Left, (box.Width - node) / (columns.Length - 1));
        float scale = columns.Select(column => (Total: column.Sum(static station => station.Value), Space: box.Height - ((column.Length - 1) * spacing)))
            .Where(static column => column.Total > 0f).Select(static column => column.Space / column.Total).DefaultIfEmpty(0f).Min();

        float Middle(ImmutableArray<float[]> tops, (int Column, int Slot) at) => tops[at.Column][at.Slot] + (columns[at.Column][at.Slot].Value * scale / 2f);

        float[] Collided(Station[] column, float[] wanted) {
            int[] order = [.. Enumerable.Range(0, wanted.Length).OrderBy(slot => wanted[slot])];
            float[] pushed = [.. SuperEnumerable.Scan(order, (Top: box.Top, Floor: box.Top), (held, slot) => float.Max(wanted[slot], held.Floor) switch {
                var top => (top, top + (column[slot].Value * scale) + spacing),
            }).Skip(1).Select(static held => held.Top)];
            float[] settled = [.. SuperEnumerable.Scan(Enumerable.Range(1, order.Length), (Top: box.Bottom, Ceiling: box.Bottom), (held, back) => float.Min(pushed[^back], held.Ceiling - (column[order[^back]].Value * scale)) switch {
                var top => (top, top - spacing),
            }).Skip(1).Select(static held => held.Top)];
            System.Array.Reverse(order);
            System.Array.Sort(order, settled);
            return settled;
        }

        ImmutableArray<float[]> Toward(ImmutableArray<float[]> tops, int column, Func<Station, Link[]> linked, float alpha)
            => tops.SetItem(column, Collided(columns[column], [.. columns[column].Select((station, slot) => (Links: linked(station), Weight: linked(station).Sum(static link => link.Flow.Weight)) switch {
                (var links, > 0f and var weight) => tops[column][slot] + (alpha * ((links.Sum(link => Middle(tops, link.At) * link.Flow.Weight) / weight) - Middle(tops, (column, slot)))),
                _ => tops[column][slot],
            })]));

        ImmutableArray<float[]> tops = Enumerable.Range(0, Relaxations).Aggregate(
            columns.Select(column => (float[])[.. SuperEnumerable.Scan(column, box.Top, (top, station) => top + (station.Value * scale) + spacing).Take(column.Length)]).ToImmutableArray(),
            (held, iteration) => MathF.Pow(0.99f, iteration) switch {
                var alpha => Enumerable.Range(0, columns.Length).Aggregate(
                    Enumerable.Range(1, columns.Length).Aggregate(held, (state, back) => Toward(state, columns.Length - back, static station => station.Leaving, alpha)),
                    (state, column) => Toward(state, column, static station => station.Entering, alpha)),
            });

        FrozenDictionary<Key, SKPoint> Ends(Func<Station, Link[]> linked, float side)
            => columns.SelectMany((column, rank) => column.SelectMany((station, slot) => linked(station).OrderBy(link => Middle(tops, link.At)).ToArray() switch {
                var sorted => sorted.Zip(SuperEnumerable.Scan(sorted, 0f, static (sum, link) => sum + link.Flow.Weight), (link, offset) => (link.Flow.Key, At: new SKPoint(left + (rank * stride) + side, tops[rank][slot] + (offset * scale)))),
            })).ToFrozenDictionary(static held => held.Key, static held => held.At);

        (FrozenDictionary<Key, SKPoint> leaving, FrozenDictionary<Key, SKPoint> entering) = (Ends(static station => station.Leaving, node), Ends(static station => station.Entering, 0f));
        return new Network(
            toSeq(columns.SelectMany((column, rank) => column.Select((station, slot) => (Station: station, Rect: SKRect.Create(left + (rank * stride), tops[rank][slot], node, station.Value * scale)))))
                .Choose(held => Rectangle(frame, held.Station.Key, held.Station.Value, held.Rect)),
            flows.Choose(flow => (From: leaving[flow.Key], To: entering[flow.Key], Thickness: new SKPoint(0f, flow.Weight * scale)) switch {
                var (from, to, thickness) => Unframed(frame, [from, to, to + thickness, from + thickness])
                    .Map(link => new Arranged(flow.Key, Vector2.Lerp(link[0], link[3], 0.5f), flow.Weight, new Figure.Path(link) { Closed = true, Interpolation = Interpolation.BumpX })),
            }));
    }

    private readonly record struct Link(Flow Flow, (int Column, int Slot) At);

    private sealed record Station(Key Key, Link[] Leaving, Link[] Entering) {
        internal float Value { get; } = float.Max(Leaving.Sum(static link => link.Flow.Weight), Entering.Sum(static link => link.Flow.Weight));

        internal static Station[][] Columns(BidirectionalGraph<Key, TaggedEdge<Key, Flow>> graph) {
            HashMap<Key, int> ranks = toSeq(graph.SourceFirstBidirectionalTopologicalSort()).Fold(HashMap<Key, int>(), (held, key) => held.Add(key, graph.InEdges(key).Select(edge => held[edge.Source] + 1).DefaultIfEmpty(0).Max()));
            Key[][] columns = [.. graph.Vertices.GroupBy(key => ranks[key]).OrderBy(static column => column.Key).Select(static column => column.ToArray())];
            FrozenDictionary<Key, (int Column, int Slot)> placed = columns.SelectMany(static (column, rank) => column.Select((key, slot) => (Key: key, At: (Column: rank, Slot: slot)))).ToFrozenDictionary(static held => held.Key, static held => held.At);
            return System.Array.ConvertAll(columns, column => System.Array.ConvertAll(column, key => new Station(
                key,
                [.. graph.OutEdges(key).Select(edge => new Link(edge.Tag, placed[edge.Target]))],
                [.. graph.InEdges(key).Select(edge => new Link(edge.Tag, placed[edge.Source]))])));
        }
    }

    public static Fin<Network> Chord(PlotPlane.Polar plane, Seq<Key> groups, Matrix<float> matrix, Fraction gap, Fraction inner) {
        int count = groups.Count;
        float[][] cells = matrix.ToRowArrays();
        float[] totals = System.Array.ConvertAll(cells, static row => TensorPrimitives.Sum<float>(row));
        float total = TensorPrimitives.Sum<float>(totals);
        return Fault.Unless(matrix.RowCount == count && matrix.ColumnCount == count && matrix.ForAll(static cell => float.IsFinite(cell) && cell >= 0f) && total > 0f && count * (float)gap < 1f, UIReason.Range, (count, total, gap))
            .Map(_ => {
                (float share, float radius) = ((1f - (count * (float)gap)) / total, (float)inner);
                float[] starts = [.. SuperEnumerable.Scan(totals, 0f, (start, sum) => start + (sum * share) + (float)gap)];
                (float Low, float High)[][] slices = [.. cells.Zip(starts, (row, start) => ((float Low, float High)[])[.. row.Zip(SuperEnumerable.Scan(row, start, (at, cell) => at + (cell * share)), (cell, low) => (low, low + (cell * share)))])];
                return new Network(
                    groups.Choose((index, key) => (Low: starts[index], High: starts[index] + (totals[index] * share)) switch {
                        var arc => Figure.Region.Spanning(plane.Value(PhysicalAxis.Horizontal, arc.Low), plane.Value(PhysicalAxis.Horizontal, arc.High), plane.Value(PhysicalAxis.Vertical, radius), plane.Value(PhysicalAxis.Vertical, 1f))
                            .Map(region => new Arranged(key, plane.Valued(new Vector2((arc.Low + arc.High) / 2f, 1f)), totals[index], region)),
                    }).Strict(),
                    toSeq(from row in Enumerable.Range(0, count)
                          from column in Enumerable.Range(row, count - row)
                          let weight = cells[row][column] + (row == column ? 0f : cells[column][row])
                          where weight > 0f
                          let source = slices[row][column]
                          let target = slices[column][row]
                          let outline = toSeq(plane.Valued([
                              new(source.Low, radius), new(source.High, radius), .. Bend(source.High, target.Low, radius),
                              new(target.Low, radius), new(target.High, radius), .. Bend(target.High, source.Low, radius),
                          ]))
                          select new Arranged(new Key.Ordinal((uint)((row * count) + column)), outline[0], weight, new Figure.Path(outline) { Closed = true })).Strict());
            });
    }

    private static Vector2[] Bend(float from, float to, float radius) {
        (Vector2 start, Vector2 end) = (Circled(from, radius), Circled(to, radius));
        int steps = int.Max(2, (int)MathF.Ceiling(float.RadiansToDegrees(Vector2.Distance(start, end))));
        return [.. Enumerable.Range(1, steps - 1).Select(step => step / (float)steps).Select(along => (((1f - along) * (1f - along) * start) + (along * along * end)) switch {
            var at => new Vector2(Euclid.Modulus(MathF.Atan2(at.Y, at.X) / MathF.Tau, 1f), at.Length()),
        })];
    }

    private static Vector2 Circled(float turn, float radius) => MathF.SinCos(MathF.Tau * turn) switch { var (sin, cos) => new Vector2(cos, sin) * radius };

    // --- [FIELDS]

    private const int Corners = 4;

    private static readonly (int From, int To)[][] s_parted = [.. Enumerable.Range(0, 1 << Corners).Select(static shape => Cuts(shape, Corners - 1))];
    private static readonly (int From, int To)[][] s_joined = [.. Enumerable.Range(0, 1 << Corners).Select(static shape => Cuts(shape, 1))];

    private static (int From, int To)[] Cuts(int shape, int turn) {
        bool Inside(int corner) => ((shape >> (corner % Corners)) & 1) is 1;
        return [.. from leaving in Enumerable.Range(0, Corners)
                   where Inside(leaving) && !Inside(leaving + 1)
                   select (leaving, Enumerable.Range(1, Corners - 1).Select(step => (leaving + (turn * step)) % Corners).First(edge => !Inside(edge) && Inside(edge + 1)))];
    }

    public static Seq<Arranged> Contours(PlotPlane plane, Figure.Field field, Seq<float> thresholds) {
        int width = field.Columns + 2;
        float[] heights = new float[width * (field.Rows + 2)];
        System.Array.Fill(heights, float.NegativeInfinity);
        field.Values.Values.Span.AsSpan2D(field.Rows, field.Columns).CopyTo(new Span2D<float>(heights, field.Rows + 2, width)[1..^1, 1..^1]);
        Vector2 Center(int node) => new(((node % width) - 0.5f) / field.Columns, ((node / width) - 0.5f) / field.Rows);
        return thresholds.Bind(threshold => Ringed(threshold).Map(ring => (Ring: ring, Threshold: threshold)))
            .Map((held, index) => new Arranged(new Key.Ordinal((uint)index), held.Ring.Vertices[0], held.Threshold, held.Ring)).Strict();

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
                                           select (From: (2L * node) + edges[cut.From], To: (2L * node) + edges[cut.To])).ToDictionary(static cut => cut.From, static cut => cut.To);
            (SKPoint[] Ring, float Area)[] rings = [.. next.Keys.ToArray()
                .Select(start => toSeq(LanguageExt.List.unfold(start, edge => next.Remove(edge, out long following) ? Some((Crossed(edge), following)) : None)).ToArray())
                .Select(static ring => (Ring: ring, Area: Enumerable.Range(0, ring.Length).Sum(index => Vector2.Cross(ring[index], ring[(index + 1) % ring.Length]))))
                .Where(static held => held.Area is not 0f)];
            SKPoint[][] outers = [.. rings.Where(static held => held.Area > 0f).OrderBy(static held => held.Area).Select(static held => held.Ring)];
            ILookup<int, SKPoint[]> holes = rings.Where(static held => held.Area < 0f)
                .ToLookup(held => System.Array.FindIndex(outers, outer => System.Array.Exists(held.Ring, at => Figure.Inside([outer], at))), static held => held.Ring);
            return toSeq(outers).Map((outer, index) => new Figure.Path(Placed(outer)) { Closed = true, Holes = toSeq(holes[index]).Map(Placed).Strict() });
        }

        Seq<Vector2> Placed(SKPoint[] ring) => toSeq(plane.Valued(MemoryMarshal.Cast<SKPoint, Vector2>(ring.DistinctUntilChanged().ToArray())));
    }

    public static Seq<Arranged> Hexbins(PlotFrame frame, Seq<Vector2> points, Factor radius) {
        (float across, float down, SKPoint origin) = ((float)radius * MathF.Sqrt(3f), (float)radius * 1.5f, frame.Box.Location);
        SKPoint[] corners = [.. Enumerable.Range(0, 6).Select(corner => (SKPoint)Circled((corner + 0.5f) / 6f, (float)radius))];
        return toSeq(frame.Placed(points).Where(static at => float.IsFinite(at.X) && float.IsFinite(at.Y)).CountBy(at => Binned(at - origin, across, down))).Choose(bin =>
            (origin + new SKPoint((bin.Key.Column + (int.IsOddInteger(bin.Key.Row) ? 0.5f : 0f)) * across, bin.Key.Row * down)) switch {
                var middle => from center in frame.Valued(middle)
                              from outline in Unframed(frame, System.Array.ConvertAll(corners, corner => middle + corner))
                              select new Arranged(new Key.Ordinal(unchecked((ushort)bin.Key.Column | ((uint)(ushort)bin.Key.Row << 16))), center, bin.Value, new Figure.Path(outline) { Closed = true }),
            }).Strict();
    }

    private static (int Column, int Row) Binned(SKPoint at, float across, float down) {
        float row = at.Y / down;
        int j = int.CreateSaturating(MathF.Round(row, MidpointRounding.ToEven));
        float stagger = int.IsOddInteger(j) ? 0.5f : -0.5f;
        float column = (at.X / across) - float.Max(stagger, 0f);
        int i = int.CreateSaturating(MathF.Round(column, MidpointRounding.ToEven));
        float rowOffset = row - j;
        (float otherI, int otherJ) = (i + ((column < i ? -1f : 1f) / 2f), j + (row < j ? -1 : 1));
        bool farther = MathF.Abs(rowOffset) * 3f > 1f && ((column - i) * (column - i)) + (rowOffset * rowOffset) > ((column - otherI) * (column - otherI)) + ((row - otherJ) * (row - otherJ));
        return farther ? (int.CreateSaturating(MathF.Round(otherI + stagger, MidpointRounding.ToEven)), otherJ) : (i, j);
    }

    // --- [DISTRIBUTIONS]

    private const float Slack = 1e-5f;

    public static Figure.Points Dodged(PlotFrame frame, PhysicalAxis along, Seq<float> values, Factor radius) {
        float reach = 2f * (float)radius;
        float[] placed = Positions(frame, along, values);
        int[] order = [.. Enumerable.Range(0, placed.Length).OrderBy(index => placed[index])];
        float[] offsets = [.. SuperEnumerable.Scan(order, (Near: Seq<(float At, float Offset)>(), Offset: 0f), (held, index) => {
            Seq<(float At, float Offset)> near = held.Near.Filter(other => other.At >= placed[index] - reach).Strict();
            (float Offset, float Clear)[] clear = [.. near.Map(other => (other.Offset, MathF.Sqrt((reach * reach) - ((other.At - placed[index]) * (other.At - placed[index])))))];
            float offset = clear.SelectMany(static other => (float[])[other.Offset + other.Clear, other.Offset - other.Clear]).Prepend(0f).OrderBy(MathF.Abs)
                .First(candidate => System.Array.TrueForAll(clear, other => MathF.Abs(candidate - other.Offset) >= other.Clear - (Slack * reach)));
            return (near.Add((placed[index], offset)), offset);
        }).Skip(1).Select(static held => held.Offset)];
        System.Array.Sort(order, offsets);
        return Spread(frame, along, placed, offsets);
    }

    public static Figure.Points Jittered(PlotFrame frame, PhysicalAxis along, Seq<float> values, Factor width, int seed)
        => Spread(frame, along, Positions(frame, along, values), System.Array.ConvertAll(Xoshiro256StarStar.Doubles(values.Count, seed), uniform => ((float)uniform - 0.5f) * (float)width));

    private static Figure.Points Spread(PlotFrame frame, PhysicalAxis along, float[] placed, float[] offsets) {
        float middle = frame.Box switch { var box => along.Cross.Of(new Vector2(box.MidX, box.MidY)) };
        return new Figure.Points(Unframed(frame, [.. placed.Zip(offsets, (at, offset) => (SKPoint)along.With(along.Cross.With(Vector2.Zero, middle + offset), at))]).IfNone([]));
    }

    // --- [MESHES]

    public static Network Triangulated(PlotFrame frame, Seq<Vector2> sites) {
        Coordinate[] framed = System.Array.ConvertAll(frame.Placed(sites), static at => at.Coordinate);
        DelaunayTriangulationBuilder builder = new();
        builder.SetSites(framed);
        Geometry hull = GeometryFactory.Default.CreateMultiPointFromCoords(framed).ConvexHull();
        return new Network(
            Cells(frame, builder.GetTriangles(GeometryFactory.Default), static (_, index) => (uint)index),
            toSeq(builder.GetEdges(GeometryFactory.Default).Geometries).Map(static (edge, index) => (Edge: edge, Index: index)).Choose(held => Unframed(frame, System.Array.ConvertAll(held.Edge.Coordinates, static at => at.Point))
                .Map(line => new Arranged(new Key.Ordinal((uint)held.Index), Vector2.Lerp(line[0], line[1], 0.5f), (float)held.Edge.Length, new Figure.Path(line))))) {
            Hull = from path in hull.Paths.Head from corners in Unframed(frame, [.. path.Vertices]) select path with { Vertices = corners },
        };
    }

    public static Seq<Arranged> Voronoi(PlotFrame frame, Seq<Vector2> sites) {
        Coordinate[] framed = System.Array.ConvertAll(frame.Placed(sites), static at => at.Coordinate);
        FrozenDictionary<Coordinate, int> owners = framed.Select(static (site, index) => (Site: site, Index: index)).DistinctBy(static held => held.Site).ToFrozenDictionary(static held => held.Site, static held => held.Index);
        SKRect box = frame.Box;
        VoronoiDiagramBuilder builder = new() { ClipEnvelope = new(box.Left, box.Right, box.Top, box.Bottom) };
        builder.SetSites(framed);
        return Cells(frame, builder.GetDiagram(GeometryFactory.Default), (cell, _) => (uint)owners[(Coordinate)cell.UserData]);
    }

    private static Seq<Arranged> Cells(PlotFrame frame, Geometry cells, Func<Polygon, int, uint> owner)
        => toSeq(Range(0, cells.NumGeometries)).Choose(index =>
            from cell in Optional(cells.GetGeometryN(index) as Polygon)
            from center in frame.Valued(cell.Centroid.Coordinate.Point)
            from corners in Unframed(frame, [.. cell.ExteriorRing.Vertices])
            select new Arranged(new Key.Ordinal(owner(cell, index)), center, (float)cell.Area, new Figure.Path(corners) { Closed = true }));

    // --- [FRAMES]

    private static float[] Positions(PlotFrame frame, PhysicalAxis along, Seq<float> values) => System.Array.ConvertAll(frame.Placed(values.Map(value => along.With(Vector2.Zero, value))), at => along.Of(at));

    private static Option<Seq<Vector2>> Unframed(PlotFrame frame, SKPoint[] pixels) => frame.Valued(pixels).Map(static values => toSeq(values));

    private static Option<Arranged> Rectangle(PlotFrame frame, Key key, float weight, SKRect rect)
        => from low in frame.Valued(new SKPoint(rect.Left, rect.Bottom))
           from high in frame.Valued(new SKPoint(rect.Right, rect.Top))
           from region in Figure.Region.Spanning(low.X, high.X, low.Y, high.Y)
           select new Arranged(key, Vector2.Lerp(low, high, 0.5f), weight, region);
}
