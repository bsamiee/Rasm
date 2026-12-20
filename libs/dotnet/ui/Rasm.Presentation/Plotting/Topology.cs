using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance;
using GraphShape.Algorithms;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using MathNet.Numerics.Random;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Algorithm.Locate;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.OverlayNG;
using NetTopologySuite.Triangulate;
using QuikGraph;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Layout;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Presentation.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Arranged(Key Key, Vector2 At, float Weight, Figure Figure) {
    internal static Option<Arranged> Rectangle(PlotFrame frame, Key key, float weight, SKRect rect)
        => from low in frame.Valued(new SKPoint(rect.Left, rect.Bottom))
           from high in frame.Valued(new SKPoint(rect.Right, rect.Top))
           from region in Figure.Region.Spanning(low.X, high.X, low.Y, high.Y)
           from at in frame.Valued(new SKPoint(rect.MidX, rect.MidY))
           select new Arranged(key, at, weight, region);

    internal static Option<Arranged> Outlined(PlotFrame frame, Key key, float weight, SKPoint center, Figure.Path outline)
        => from at in frame.Valued(center)
           from path in frame.Valued(outline)
           select new Arranged(key, at, weight, path);

    internal static Vector2 Circled(float turn, float radius) {
        (float sine, float cosine) = float.SinCosPi(2f * turn);
        return new Vector2(cosine, sine) * radius;
    }
}

public sealed record Network(Seq<Arranged> Nodes, Seq<Arranged> Links) {
    public Option<Figure.Path> Hull { get; init; }
}

public sealed record Flow {
    private Flow(Key key, Key source, Key target, float weight) => (Key, Source, Target, Weight) = (key, source, target, weight);

    public Key Key { get; }
    public Key Source { get; }
    public Key Target { get; }
    public float Weight { get; }

    [MethodShape]
    public static Fin<Flow> Validated(Key key, Key source, Key target, float weight)
        => Fault.Unless(float.IsFinite(weight) && weight >= 0f && source != target, PresentationReason.Range, (source, target, weight))
            .Map(_ => new Flow(key, source, target, Samples.Canonical(weight)));
}

public sealed record Hierarchy {
    private Hierarchy(Key key, float weight, Seq<Hierarchy> members) => (Key, Weight, Members) = (key, weight, members);

    public Key Key { get; }
    public float Weight { get; }
    public Seq<Hierarchy> Members { get; }

    public static Fin<Hierarchy> Leaf(Key key, float weight)
        => Fault.Unless(float.IsFinite(weight) && weight >= 0f, PresentationReason.Range, weight).Map(_ => new Hierarchy(key, Samples.Canonical(weight), []));

    public static Hierarchy Group(Key key, Seq<Hierarchy> members) => new(key, members.Sum(static member => member.Weight), members);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GeometryTopology {
    extension(Geometry geometry) {
        public Seq<Figure.Path> Paths
            => geometry switch {
                { IsEmpty: true } => [],
                Polygon polygon => [new Figure.Path(Vertices(polygon.ExteriorRing)) { Closed = true, Holes = toSeq(polygon.InteriorRings).Map(Vertices) }],
                LineString line => [new Figure.Path(Vertices(line)) { Closed = line.IsClosed }],
                GeometryCollection collection => toSeq(collection.Geometries).Bind(static member => member.Paths),
                _ => [],
            };
    }

    private static Seq<Vector2> Vertices(LineString line)
        => toSeq(Range(0, line.NumPoints - (line.IsClosed ? 1 : 0)))
            .Map(index => new Vector2((float)line.CoordinateSequence.GetX(index), (float)line.CoordinateSequence.GetY(index))).Strict();
}

internal static class SkiaPointTopology {
    extension(SKPoint at) {
        internal Coordinate Coordinate => new(at.X, at.Y);
    }
}

public static class Distributions {
    public static Figure.Points Dodged(PlotFrame frame, PhysicalAxis along, Seq<float> values, Factor radius) {
        float reach = 2f * (float)radius;
        float[] placed = Positions(frame, along, values);
        return Spread(frame, along, placed, [.. SuperEnumerable.Scan(
                Enumerable.Range(0, placed.Length).OrderBy(index => placed[index]),
                (Near: Seq<(float At, float Offset)>(), Index: 0, Offset: 0f),
                (held, index) => {
                    float at = placed[index];
                    Seq<(float At, float Offset)> near = held.Near.Filter(other => other.At > at - reach).Strict();
                    float offset = Cleared(from other in near
                                           let clear = MathF.Sqrt(float.Max(0f, reach * reach - (other.At - at) * (other.At - at)))
                                           select (Low: other.Offset - clear, High: other.Offset + clear), 1e-5f * reach);
                    return (float.IsFinite(at) ? near.Add((at, offset)) : near, index, offset);
                })
            .Skip(1)
            .OrderBy(static held => held.Index)
            .Select(static held => held.Offset)]);
    }

    public static Figure.Points Jittered(PlotFrame frame, PhysicalAxis along, Seq<float> values, Factor width, int seed)
        => Spread(frame, along, Positions(frame, along, values),
            System.Array.ConvertAll(Xoshiro256StarStar.Doubles(values.Count, seed), uniform => ((float)uniform - 0.5f) * (float)width));

    private static float Cleared(Seq<(float Low, float High)> taken, float slack)
        => -float.MinMagnitude(
            -taken.OrderBy(static span => span.Low).Aggregate(0f, (at, span) => Blocks(span, at, slack) ? span.High : at),
            -taken.OrderByDescending(static span => span.High).Aggregate(0f, (at, span) => Blocks(span, at, slack) ? span.Low : at));

    private static bool Blocks((float Low, float High) span, float at, float slack) => span.Low + slack < at && at < span.High - slack;

    private static Figure.Points Spread(PlotFrame frame, PhysicalAxis along, float[] placed, float[] offsets) {
        float middle = along.Cross.Of(new Vector2(frame.Box.MidX, frame.Box.MidY));
        return new Figure.Points(frame.Valued([.. placed.Zip(offsets, (at, offset) => (SKPoint)along.With(along.Cross.With(Vector2.Zero, middle + offset), at))]).IfNone([]));
    }

    private static float[] Positions(PlotFrame frame, PhysicalAxis along, Seq<float> values) {
        PhysicalAxis cross = along.Cross;
        Vector2 middle = cross.With(Vector2.Zero, frame.Plane.Value(cross, (float)Fraction.Half));
        return System.Array.ConvertAll(frame.Placed(values.Map(value => along.With(middle, value))), at => along.Of(at));
    }
}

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
                                               let shape = Inside(node, threshold) | (Inside(node + 1, threshold) << 1)
                                                   | (Inside(node + _width + 1, threshold) << 2) | (Inside(node + _width, threshold) << 3)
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
            .ToLookup(held => System.Array.FindIndex(outers, outer => System.Array.Exists(held.Ring,
                at => outer.Within.Locate(at.Coordinate) is Location.Interior)), static held => held.Ring);
        return toSeq(outers)
            .Map((outer, index) => (Path: new Figure.Path(Placed(outer.Ring)) { Closed = true, Holes = toSeq(holes[index]).Map(Placed).Strict() }, Threshold: threshold));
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

    private Vector2 Center(int node) => new((node % _width - 0.5f) / _field.Columns, (node / _width - 0.5f) / _field.Rows);

    private Seq<Vector2> Placed(SKPoint[] ring) => plane.Valued([.. ring.DistinctUntilChanged().Select(static at => (Vector2)at)]);
}

public static class Densities {
    private static readonly Vector2 s_half = new(0.5f);

    public static Seq<Arranged> Contours(PlotPlane plane, Figure.Field field, Seq<float> thresholds)
        => thresholds.Bind(new Relief(plane, field).Islands).Map(static (held, index) =>
            new Arranged(new Key.Ordinal((uint)index), held.Path.Vertices[0], held.Threshold, held.Path)).Strict();

    public static Seq<Arranged> Hexbins(PlotFrame frame, Seq<Vector2> points, Factor radius) {
        Vector2 origin = frame.Box.Location;
        Vector2 pitch = new Vector2(MathF.Sqrt(3f), 3f) * (float)radius;
        Seq<Vector2> corners = toSeq(Enumerable.Range(0, 6).Select(corner => Arranged.Circled((corner + 0.5f) / 6f, (float)radius))).Strict();
        return toSeq(frame.Placed(points).Select(static at => (Vector2)at).Where(Figure.Placeable).CountBy(at => Binned(at - origin, pitch)))
            .Map(bin => (Bin: bin.Key, Count: bin.Value, Middle: origin + bin.Key * pitch))
            .Choose(held => Arranged.Outlined(
                frame,
                new Key.Path([
                    new Key.Ordinal(unchecked((uint)int.CreateSaturating(MathF.Floor(held.Bin.X)))),
                    new Key.Ordinal(unchecked((uint)int.CreateSaturating(2f * held.Bin.Y))),
                ]),
                held.Count,
                (SKPoint)held.Middle,
                new Figure.Path(corners.Map(corner => held.Middle + corner)) { Closed = true }))
            .Strict();
    }

    private static Vector2 Binned(Vector2 at, Vector2 pitch)
        => (Even: Vector2.Round(at / pitch), Odd: Vector2.Round(at / pitch - s_half) + s_half) switch {
            (var even, var odd) when Vector2.DistanceSquared(at, even * pitch) <= Vector2.DistanceSquared(at, odd * pitch) => even,
            (_, var odd) => odd,
        };
}

public static class Flows {
    public static Fin<Network> Sankey(PlotFrame frame, Seq<Flow> flows, Fraction width, Fraction gap) {
        BidirectionalGraph<Key, TaggedEdge<Key, Flow>> graph = flows.Map(static flow =>
            new TaggedEdge<Key, Flow>(flow.Source, flow.Target, flow)).ToBidirectionalGraph<Key, TaggedEdge<Key, Flow>>();
        return flows switch {
            { IsEmpty: true } => new Network([], []),
            _ => (Ranks(), Fault.Unless(!flows.HasDuplicates(static flow => flow.Key), PresentationReason.Repeated, flows.Count))
                .Apply(static (ranks, _) => ranks).As().Map(ranks => Ranked(frame, flows, graph, ranks, (float)width, (float)gap)),
        };

        Fin<Key[][]> Ranks() {
            LayeredTopologicalSortAlgorithm<Key, TaggedEdge<Key, Flow>> layers = new(graph);
            try {
                layers.Compute();
                return Fin.Succ<Key[][]>([.. layers.Layers.Select(static rank => rank.ToArray())]);
            } catch (NonAcyclicGraphException) {
                return Fault.Of(PresentationReason.Order, flows.Count);
            }
        }
    }

    private static Network Ranked(PlotFrame frame, Seq<Flow> flows, BidirectionalGraph<Key, TaggedEdge<Key, Flow>> graph, Key[][] ranks, float width, float gap) {
        HashMap<Key, (int Column, int Slot)> placed = toHashMap(ranks.SelectMany(static (rank, column) => rank.Select((key, slot) => (key, (column, slot)))));
        Station[][] columns = System.Array.ConvertAll(ranks, rank => System.Array.ConvertAll(rank, key => new Station(
            key, [.. graph.OutEdges(key).Select(edge => (edge.Tag, placed[edge.Target]))], [.. graph.InEdges(key).Select(edge => (edge.Tag, placed[edge.Source]))])));
        SKRect box = frame.Box;
        (float node, float spacing) = (width * box.Width / columns.Length, gap * box.Height / float.Max(1f, columns.Max(static column => column.Length) - 1));
        (float left, float stride) = columns.Length is 1 ? (box.Left + (box.Width - node) / 2f, 0f) : (box.Left, (box.Width - node) / (columns.Length - 1));
        float scale = columns.Select(column => (Total: column.Sum(static station => station.Value), Space: box.Height - (column.Length - 1) * spacing))
            .Where(static column => column.Total > 0f).Select(static column => column.Space / column.Total).DefaultIfEmpty(0f).Min();

        float Middle(ImmutableArray<float[]> tops, (int Column, int Slot) at) => tops[at.Column][at.Slot] + columns[at.Column][at.Slot].Value * scale / 2f;

        float[] Collided(Station[] column, float[] wanted)
            => [.. SuperEnumerable.Scan(
                    SuperEnumerable.Scan(Enumerable.Range(0, wanted.Length).OrderBy(slot => wanted[slot]), (Slot: -1, Floor: box.Top),
                        (held, slot) => (slot, float.Max(wanted[slot], held.Floor) + column[slot].Value * scale + spacing)).Skip(1).Reverse(),
                    (Slot: -1, Ceiling: box.Bottom),
                    (held, next) => (next.Slot, float.Min(next.Floor - spacing, held.Ceiling) - column[next.Slot].Value * scale - spacing)).Skip(1)
                .OrderBy(static held => held.Slot)
                .Select(held => held.Ceiling + spacing)];

        ImmutableArray<float[]> Toward(ImmutableArray<float[]> tops, int column, Func<Station, (Flow Flow, (int Column, int Slot) At)[]> linked, float alpha)
            => tops.SetItem(column, Collided(columns[column], [.. columns[column].Select(linked).Select((links, slot) => {
                (float weight, float moment) = links.Aggregate((Weight: 0f, Moment: 0f), (held, link) =>
                    (held.Weight + link.Flow.Weight, held.Moment + Middle(tops, link.At) * link.Flow.Weight));
                return weight > 0f ? tops[column][slot] + alpha * (moment / weight - Middle(tops, (column, slot))) : tops[column][slot];
            })]));

        ImmutableArray<float[]> tops = Enumerable.Range(0, 6).Select(static iteration => MathF.Pow(0.99f, iteration)).Aggregate(
            columns.Select(column => (float[])[.. SuperEnumerable.Scan(column, box.Top, (top, station) => top + station.Value * scale + spacing).Take(column.Length)])
                .ToImmutableArray(),
            (held, alpha) => Enumerable.Range(0, columns.Length).Aggregate(
                Enumerable.Range(0, columns.Length).Reverse().Aggregate(held, (state, column) => Toward(state, column, static station => station.Leaving, alpha)),
                (state, column) => Toward(state, column, static station => station.Entering, alpha)));

        (Station Station, int Rank, int Slot)[] stations = [.. columns.SelectMany(static (column, rank) =>
            column.Select((station, slot) => (Station: station, Rank: rank, Slot: slot)))];

        HashMap<Key, SKPoint> Ends(Func<Station, (Flow Flow, (int Column, int Slot) At)[]> linked, float side)
            => toHashMap(from held in stations
                         let sorted = linked(held.Station).OrderBy(link => Middle(tops, link.At)).ToArray()
                         from end in sorted.Zip(SuperEnumerable.Scan(sorted, 0f, static (sum, link) => sum + link.Flow.Weight),
                             (link, offset) => (link.Flow.Key, At: new SKPoint(left + held.Rank * stride + side, tops[held.Rank][held.Slot] + offset * scale)))
                         select end);

        (HashMap<Key, SKPoint> leaving, HashMap<Key, SKPoint> entering) = (Ends(static station => station.Leaving, node), Ends(static station => station.Entering, 0f));
        return new Network(
            toSeq(stations).Choose(held => Arranged.Rectangle(frame, held.Station.Key, held.Station.Value,
                SKRect.Create(left + held.Rank * stride, tops[held.Rank][held.Slot], node, held.Station.Value * scale))),
            flows.Map(flow => (Flow: flow, From: leaving[flow.Key], To: entering[flow.Key], Thickness: new SKPoint(0f, flow.Weight * scale)))
                .Choose(held => frame.Valued([held.From, held.To, held.To + held.Thickness, held.From + held.Thickness]).Map(link =>
                    new Arranged(held.Flow.Key, Vector2.Lerp(link[0], link[3], 0.5f), held.Flow.Weight,
                        new Figure.Path(link) { Closed = true, Interpolation = Interpolation.BumpX }))));
    }

    private sealed record Station(Key Key, (Flow Flow, (int Column, int Slot) At)[] Leaving, (Flow Flow, (int Column, int Slot) At)[] Entering) {
        internal float Value { get; } = float.Max(Leaving.Sum(static link => link.Flow.Weight), Entering.Sum(static link => link.Flow.Weight));
    }

    public static Fin<Network> Chord(PlotPlane.Polar plane, Seq<Key> groups, Matrix<float> matrix, Fraction gap, Fraction inner) {
        int count = groups.Count;
        return from _ in Fault.Unless(matrix.RowCount == count && matrix.ColumnCount == count
            && count * (float)gap < 1f, PresentationReason.Range, (count, matrix.RowCount, matrix.ColumnCount, gap))
               from unique in Fault.Unless(!groups.HasDuplicates(), PresentationReason.Repeated, groups)
               from valid in Fault.Unless(matrix.ForAll(static cell => float.IsFinite(cell) && cell >= 0f), PresentationReason.Range, matrix)
               let totals = matrix.RowSums().ToArray()
               let total = TensorPrimitives.Sum<float>(totals)
               from positive in Fault.Unless(total is > 0f and < float.PositiveInfinity, PresentationReason.Range, total)
               let cells = matrix.ToRowArrays()
               let share = (1f - count * (float)gap) / total
               let radius = (float)inner
               let starts = (float[])[.. SuperEnumerable.Scan(totals, 0f, (start, sum) => start + sum * share + (float)gap)]
               let slices = ((float Low, float High)[][])[.. cells.Zip(starts, (row, start) =>
                   ((float Low, float High)[])[.. row.Zip(SuperEnumerable.Scan(row, start, (at, cell) => at + cell * share), (cell, low) => (low, low + cell * share))])]
               select new Network(
                   groups.Map((key, index) => (Key: key, Low: starts[index], High: starts[index] + totals[index] * share, Total: totals[index]))
                       .Choose(held => Figure.Region.Spanning(plane.Value(PhysicalAxis.Horizontal, held.Low),
                           plane.Value(PhysicalAxis.Horizontal, held.High), plane.Value(PhysicalAxis.Vertical, radius), plane.Value(PhysicalAxis.Vertical, 1f))
                           .Map(region => new Arranged(held.Key, plane.Valued([new Vector2((held.Low + held.High) / 2f, 1f)])[0], held.Total, region))).Strict(),
                   toSeq(from row in Enumerable.Range(0, count)
                         from column in Enumerable.Range(row, count - row)
                         let weight = cells[row][column] + (row == column ? 0f : cells[column][row])
                         where weight > 0f
                         let source = slices[row][column]
                         let target = slices[column][row]
                         let outline = plane.Valued(row == column
                             ? [new(source.Low, radius), new(source.High, radius), .. Bend(source.High, source.Low, radius)]
                             : [
                                 new(source.Low, radius), new(source.High, radius), .. Bend(source.High, target.Low, radius),
                                 new(target.Low, radius), new(target.High, radius), .. Bend(target.High, source.Low, radius),
                             ])
                         select new Arranged(new Key.Ordinal((uint)(row * count + column)), outline[0], weight, new Figure.Path(outline) { Closed = true })).Strict());
    }

    private static Vector2[] Bend(float from, float to, float radius) {
        (Vector2 start, Vector2 end) = (Arranged.Circled(from, radius), Arranged.Circled(to, radius));
        int steps = int.Max(2, int.CreateSaturating(MathF.Ceiling(float.RadiansToDegrees(Vector2.Distance(start, end)))));
        return [.. Enumerable.Range(1, steps - 1)
            .Select(step => step / (float)steps)
            .Select(along => (1f - along) * (1f - along) * start + along * along * end)
            .Select(static at => new Vector2(Euclid.Modulus(MathF.Atan2(at.Y, at.X) / MathF.Tau, 1f), at.Length()))];
    }
}

public static class Hierarchies {
    public static Fin<Seq<Arranged>> Treemap(PlotFrame frame, Hierarchy root, float inner = 0f, float outer = 0f)
        => Fault.Unless(float.IsFinite(inner) && float.IsFinite(outer) && inner >= 0f && outer >= 0f, PresentationReason.Range, (inner, outer)).Map(_ => {
            float half = inner / 2f;
            return toSeq(SuperEnumerable.TraverseDepthFirst((Node: root, Rect: frame.Box), held =>
                held.Node.Members.Filter(static member => member.Weight > 0f).OrderByDescending(static member => member.Weight).ToArray() switch {
                    [] => [],
                    var items => Squarified(items, Deflated(held.Rect, outer - half)).Map(section => (section.Node, Rect: Deflated(section.Rect, half))),
                })).Choose(held => Arranged.Rectangle(frame, held.Node.Key, held.Node.Weight, held.Rect));
        });

    public static Network Tree(PlotFrame frame, Hierarchy root) {
        Branch trunk = Branch.Of(root);
        SKRect box = frame.Box;
        (float low, float high, int deepest) = (trunk.Contour.Min(static depth => depth.Left) + trunk.Drift,
            trunk.Contour.Max(static depth => depth.Right) + trunk.Drift, trunk.Contour.Count - 1);
        SKPoint Placed(Vector2 at) => new(box.Left + (high > low ? (at.X - low) / (high - low) : 0.5f) * box.Width, box.Top + (deepest > 0 ? at.Y / deepest : 0f) * box.Height);
        Seq<(Hierarchy Node, Vector2 At, Option<Vector2> From)> spots =
            toSeq(SuperEnumerable.TraverseDepthFirst((Branch: trunk, At: Vector2.Zero, From: Option<Vector2>.None), static held =>
            held.Branch.Members.Map(member => (member.Branch, held.At + new Vector2(member.Offset, 1f), Some(held.At)))))
                .Map(static held => (held.Branch.Node, held.At, held.From)).Strict();
        return new Network(
            spots.Choose(spot => frame.Valued(Placed(spot.At)).Map(at => new Arranged(spot.Node.Key, at, spot.Node.Weight, new Figure.Points([at])))),
            spots.Choose(spot => spot.From.Bind(from => frame.Valued([Placed(from), Placed(spot.At)]))
                .Map(link => new Arranged(spot.Node.Key, link[1], spot.Node.Weight, new Figure.Path(link) { Interpolation = Interpolation.BumpY }))));
    }

    private sealed record Branch(Hierarchy Node, Seq<(Branch Branch, float Offset)> Members, float Drift, Seq<(float Left, float Right)> Contour) {
        internal static Branch Of(Hierarchy root)
            => toSeq(SuperEnumerable.TraverseDepthFirst(root, static node => node.Members).Reverse())
                .Fold(Seq<Branch>(), static (built, node) => Trunk(node, built.Take(node.Members.Count)).Cons(built.Skip(node.Members.Count)))[0];

        private static Branch Trunk(Hierarchy node, Seq<Branch> grown) {
            Branch joined = grown.Fold(new Branch(node, [], 0f, []), static (held, branch) => held.Beside(branch));
            float shift = -joined.Members.Last.Map(static last => last.Offset).IfNone(0f) / 2f;
            float drift = joined.Drift + shift;
            return new Branch(node, joined.Members.Map(member => (member.Branch, member.Offset + shift)).Strict(), drift, (Left: -drift, Right: -drift).Cons(joined.Contour));
        }

        private Branch Beside(Branch branch) {
            float between = branch.Drift - Drift;
            float offset = Contour.Zip(branch.Contour, (one, two) => one.Right - two.Left - between + 1f).DefaultIfEmpty(0f).Max();
            return this with {
                Members = Members.Add((branch, offset)),
                Drift = Contour.IsEmpty ? branch.Drift : Drift,
                Contour = Contour.IsEmpty ? branch.Contour : Joined(Contour, branch.Contour, between + offset),
            };
        }

        private static Seq<(float Left, float Right)> Joined(Seq<(float Left, float Right)> one, Seq<(float Left, float Right)> two, float by)
            => (toSeq(one.Zip(two, (left, right) => (Left: float.Min(left.Left, right.Left + by), Right: float.Max(left.Right, right.Right + by))))
                + one.Skip(two.Count)
                + two.Skip(one.Count).Map(depth => (Left: depth.Left + by, Right: depth.Right + by))).Strict();
    }

    private static Seq<(Hierarchy Node, SKRect Rect)> Squarified(Hierarchy[] items, SKRect rect) {
        double[] sums = [.. SuperEnumerable.Scan(items, 0d, static (sum, item) => sum + item.Weight)];
        double Weight(int start, int count) => sums[start + count] - sums[start];

        static SKRect Slice(SKRect bounds, PhysicalAxis axis, double low, double high) {
            float Edge(double share) => (float)double.Lerp(axis.Of(bounds.Location), axis.End(bounds), share);
            (float start, float end) = (Edge(low), Edge(high));
            return axis.Map(horizontal: bounds with { Left = start, Right = end }, vertical: bounds with { Top = start, Bottom = end });
        }

        return toSeq(LanguageExt.List.unfold((Start: 0, Space: rect), held =>
            from space in Some(held.Space)
            where held.Start < items.Length && space.Width > 0f && space.Height > 0f
            let along = space.Width >= space.Height ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical
            let remaining = sums[^1] - sums[held.Start]
            let square = remaining * along.Cross.Of(space.Size) / along.Of(space.Size)
            let worst = fun((int count) => {
                double sum = Weight(held.Start, count);
                return double.Max(square * items[held.Start].Weight / (sum * sum), sum * sum / (square * items[held.Start + count - 1].Weight));
            })
            let taken = Enumerable.Range(1, items.Length - held.Start).TakeWhile(count => count is 1 || worst(count) <= worst(count - 1)).Last()
            let weight = Weight(held.Start, taken)
            let share = weight / remaining
            let strip = Slice(space, along, 0d, share)
            select (toSeq(Enumerable.Range(0, taken)).Map(index => (items[held.Start + index], Slice(strip, along.Cross,
                Weight(held.Start, index) / weight, Weight(held.Start, index + 1) / weight))),
                (held.Start + taken, Slice(space, along, share, 1d))))).Flatten();
    }

    private static SKRect Deflated(SKRect rect, float by) => SKRect.Inflate(rect, -float.Min(by, rect.Width / 2f), -float.Min(by, rect.Height / 2f));
}

public static class Meshes {
    public static Network Triangulated(PlotFrame frame, Seq<Vector2> sites) {
        Coordinate[] sited = [.. Sited(frame, sites).Map(static site => site.At)];
        DelaunayTriangulationBuilder mesh = new();
        mesh.SetSites(sited);
        return new Network(Meshed(frame, sited, mesh.GetTriangles), Meshed(frame, sited, mesh.GetEdges)) {
            Hull = new ConvexHull(sited, GeometryFactory.Default).GetConvexHull().Paths.Head.Bind(frame.Valued),
        };
    }

    public static Seq<Arranged> Voronoi(PlotFrame frame, Seq<Vector2> sites) {
        Seq<(Coordinate At, int Index)> sited = Sited(frame, sites);
        Coordinate[] placed = [.. sited.Map(static site => site.At)];
        SKRect box = frame.Box;
        Envelope bounds = new(box.Left, box.Right, box.Top, box.Bottom);
        Envelope extent = DelaunayTriangulationBuilder.Envelope(placed);
        extent.ExpandToInclude(bounds);
        RingClipper clipper = new(bounds);
        HashMap<Coordinate, int> owners = toHashMap(sited);
        VoronoiDiagramBuilder diagram = new() { ClipEnvelope = extent };
        diagram.SetSites(placed);
        return toSeq(diagram.GetSubdivision().GetVoronoiDiagram(GeometryFactory.Default).Geometries.OfType<Polygon>())
            .Choose(cell => from owner in cell.UserData is Coordinate at ? owners.Find(at) : None
                            let ring = clipper.Clip(cell.Shell.Coordinates)
                            where ring.Length > 3
                            from formed in Celled(frame, (uint)owner, GeometryFactory.Default.CreatePolygon(ring))
                            select formed).Strict();
    }

    private static Seq<(Coordinate At, int Index)> Sited(PlotFrame frame, Seq<Vector2> sites)
        => toSeq(frame.Placed(sites).Select(static (at, index) => (At: at, Index: index)).Where(static site => Figure.Placeable(site.At))
            .DistinctBy(static site => site.At).Select(static site => (At: site.At.Coordinate, site.Index))).Strict();

    private static Seq<Arranged> Meshed(PlotFrame frame, Coordinate[] sites, Func<GeometryFactory, GeometryCollection> mesh)
        => sites switch {
            [_, _, ..] => toSeq(mesh(GeometryFactory.Default).Geometries).Choose((index, cell) => Celled(frame, (uint)index, cell)).Strict(),
            _ => [],
        };

    private static Option<Arranged> Celled(PlotFrame frame, uint key, Geometry cell)
        => from path in cell.Paths.Head
           let center = cell.Centroid
           from arranged in Arranged.Outlined(frame, new Key.Ordinal(key), (float)(cell is Polygon ? cell.Area : cell.Length), new SKPoint((float)center.X, (float)center.Y), path)
           select arranged;
}
