using System.Collections.Generic;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using GraphShape.Algorithms;
using GraphShape.Algorithms.Layout;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using MathNet.Numerics.Random;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.OverlayNG;
using NetTopologySuite.Operation.Polygonize;
using NetTopologySuite.Triangulate;
using QuikGraph;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Arranged(Key Key, Vector2 At, float Weight, Figure Figure) {
    public Seq<int> Sources { get; init; }

    internal static Option<Arranged> Rectangle(PlotFrame frame, Key key, float weight, SKRect rect) {
        SKPoint center = new(rect.MidX, rect.MidY);
        return frame.Plane.Separable && frame.Matrix is { SkewX: 0f, SkewY: 0f, Persp0: 0f, Persp1: 0f, Persp2: 1f }
            ? from low in frame.Valued(new SKPoint(rect.Left, rect.Bottom))
              from high in frame.Valued(new SKPoint(rect.Right, rect.Top))
              from region in Figure.Region.Spanning(low.X, high.X, low.Y, high.Y)
              from at in frame.Valued(center)
              select new Arranged(key, at, weight, region)
            : Outlined(frame, key, weight, center, new Figure.Path([rect.Location, new(rect.Right, rect.Top), new(rect.Right, rect.Bottom), new(rect.Left, rect.Bottom)]) {
                Closed = true,
            });
    }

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
        => Fault.Unless(float.IsFinite(weight) && weight >= 0f && source != target, SkiaReason.Range, (source, target, weight))
            .Map(_ => new Flow(key, source, target, Samples.Canonical(weight)));
}

public sealed record Hierarchy {
    private Hierarchy(Key key, float weight, Seq<Hierarchy> members) => (Key, Weight, Members) = (key, weight, members);

    public Key Key { get; }
    public float Weight { get; }
    public Seq<Hierarchy> Members { get; }

    public static Fin<Hierarchy> Leaf(Key key, float weight)
        => Fault.Unless(float.IsFinite(weight) && weight >= 0f, SkiaReason.Range, weight).Map(_ => new Hierarchy(key, Samples.Canonical(weight), []));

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
        double reach = 2d * (float)radius;
        float[] placed = Positions(frame, along, values);
        return Spread(frame, along, placed, [.. SuperEnumerable.Scan(
                Enumerable.Range(0, placed.Length).OrderBy(index => placed[index]),
                (Near: Seq<(float At, float Offset)>(), Index: 0, Offset: 0f),
                (held, index) => {
                    float at = placed[index];
                    Seq<(float At, float Offset)> near = held.Near.Filter(other => other.At > at - reach).Strict();
                    float offset = Cleared(from other in near
                                           let apart = (double)at - other.At
                                           let clear = Math.Sqrt((reach - apart) * (reach + apart))
                                           select (Low: other.Offset - clear, High: other.Offset + clear));
                    return (float.IsFinite(at) ? near.Add((at, offset)) : near, index, offset);
                })
            .Skip(1)
            .OrderBy(static held => held.Index)
            .Select(static held => held.Offset)]);
    }

    public static Figure.Points Jittered(PlotFrame frame, PhysicalAxis along, Seq<float> values, Factor width, int seed)
        => Spread(frame, along, Positions(frame, along, values),
            System.Array.ConvertAll(Xoshiro256StarStar.Doubles(values.Count, seed), uniform => ((float)uniform - 0.5f) * (float)width));

    private static float Cleared(Seq<(double Low, double High)> taken)
        => toSeq(taken.OrderBy(static span => span.Low))
            .Fold((Active: Option<(double Low, double High)>.None, Blocked: Option<double>.None), static (state, span) => {
                (double low, double high) = state.Active.Match(
                    Some: current => span.Low < current.High ? (current.Low, double.Max(current.High, span.High)) : span,
                    None: () => span);
                return (Some((low, high)), low < 0d && high > 0d ? Some(-double.MinMagnitude(-high, -low)) : state.Blocked);
            }).Blocked.Map(static edge => (float)edge is var at && Math.Abs(at) < Math.Abs(edge)
                ? float.CopySign(float.BitIncrement(float.Abs(at)), at) : at).IfNone(0f);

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

file sealed class Contours(PlotPlane plane, Figure.Field field) {
    private const int Corners = 4;

    private static readonly (int From, int To)[][] s_parted = [.. Enumerable.Range(0, 1 << Corners).Select(static shape => Cuts(shape, Corners - 1))];
    private static readonly (int From, int To)[][] s_joined = [.. Enumerable.Range(0, 1 << Corners).Select(static shape => Cuts(shape, 1))];

    private readonly Figure.Field _field = field;
    private readonly int _width = field.Columns + 2;
    private readonly float[] _heights = Padded(field);
    private readonly float[] _rowHigh = RowHigh(field);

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
                          select geometry.CreateLineString([start.Coordinate, end.Coordinate])]);
            return toSeq(polygons.GetPolygons().OrderBy(static polygon => polygon.Area)).Bind(static polygon => polygon.Paths)
                .Map(path => (path with { Vertices = Placed(path.Vertices), Holes = path.Holes.Map(Placed).Strict() }, level));
        }).IfNone([]);

    private static float[] RowHigh(Figure.Field field) {
        float[] strip = [.. Enumerable.Range(0, field.Rows).Select(row => Reach.Of(field.Values.Items.AsSpan(row * field.Columns, field.Columns)).High)];
        return [.. Enumerable.Range(0, field.Rows + 1).Select(row => float.Max(
            row > 0 ? strip[row - 1] : float.NegativeInfinity,
            row < field.Rows ? strip[row] : float.NegativeInfinity))];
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

public static class Flows {
    public static Fin<Network> Sankey(PlotFrame frame, Seq<Flow> flows, Fraction width, Fraction gap) {
        BidirectionalGraph<Key, TaggedEdge<Key, Flow>> graph = flows.Map(static flow =>
            new TaggedEdge<Key, Flow>(flow.Source, flow.Target, flow)).ToBidirectionalGraph<Key, TaggedEdge<Key, Flow>>();
        return flows switch {
            { IsEmpty: true } => new Network([], []),
            _ => (Ranks(), Fault.Unless(!flows.HasDuplicates(static flow => flow.Key), SkiaReason.Repeated, flows.Count))
                .Apply(static (ranks, _) => ranks).As().Map(ranks => Ranked(frame, flows, graph, ranks, (float)width, (float)gap)),
        };

        Fin<Key[][]> Ranks() {
            LayeredTopologicalSortAlgorithm<Key, TaggedEdge<Key, Flow>> layers = new(graph);
            try {
                layers.Compute();
                return Fin.Succ<Key[][]>([.. layers.Layers.Select(static rank => rank.ToArray())]);
            } catch (NonAcyclicGraphException) {
                return Fault.Of(SkiaReason.Order, flows.Count);
            }
        }
    }

    private static Network Ranked(PlotFrame frame, Seq<Flow> flows, BidirectionalGraph<Key, TaggedEdge<Key, Flow>> graph, Key[][] ranks, float width, float gap) {
        SKRect box = frame.Box;
        Key[] nodes = [.. ranks.SelectMany(static rank => rank)];
        Dictionary<Key, double> weights = nodes.ToDictionary(static key => key, key => double.Max(
            graph.InEdges(key).Sum(static edge => (double)edge.Tag.Weight), graph.OutEdges(key).Sum(static edge => (double)edge.Tag.Weight)));
        float node = width * box.Width / ranks.Length;
        double spacing = gap * (double)box.Height / int.Max(1, ranks.Max(static rank => rank.Length) - 1);
        double[] totals = System.Array.ConvertAll(ranks, rank => rank.Sum(key => weights[key]));
        double scale = totals.Select((mass, rank) => mass > 0d ? (box.Height - (ranks[rank].Length - 1) * spacing) / mass : double.PositiveInfinity)
            .Min() is < double.PositiveInfinity and var fitted ? fitted : 0d;
        Dictionary<Key, SKRect> placed = [with(nodes.Length)];
        for (int rank = 0; rank < ranks.Length; rank++) Place(rank, outgoing: false);
        for (int rank = ranks.Length - 1; rank >= 0; rank--) Place(rank, outgoing: true);

        (HashMap<Key, SKPoint> leaving, HashMap<Key, SKPoint> entering) = (Ends(outgoing: true), Ends(outgoing: false));
        return new Network(
            toSeq(nodes).Choose(key => Arranged.Rectangle(frame, key, (float)double.Min(weights[key], float.MaxValue), placed[key])),
            flows.Map(flow => (Flow: flow, From: leaving[flow.Key], To: entering[flow.Key], Thickness: new SKPoint(0f, (float)(flow.Weight * scale))))
                .Choose(held => frame.Valued([held.From, held.To, held.To + held.Thickness, held.From + held.Thickness]).Map(link =>
                    new Arranged(held.Flow.Key, Vector2.Lerp(link[0], link[3], 0.5f), held.Flow.Weight,
                        new Figure.Path(link) { Closed = true, Interpolation = Interpolation.BumpX }))));

        IEnumerable<(Flow Flow, Key Other)> Linked(Key key, bool outgoing) => outgoing
            ? graph.OutEdges(key).Select(static edge => (edge.Tag, edge.Target)) : graph.InEdges(key).Select(static edge => (edge.Tag, edge.Source));

        void Place(int rank, bool outgoing) {
            double used = totals[rank] * scale + (ranks[rank].Length - 1) * spacing;
            float left = float.Lerp(box.Left, box.Right - node, ranks.Length is 1 ? 0.5f : rank / (ranks.Length - 1f));
            Key[] ordered = [.. ranks[rank].OrderBy(key => {
                (double moment, double mass) = Linked(key, outgoing).Aggregate((Moment: 0d, Mass: 0d), (sum, link) =>
                    placed.TryGetValue(link.Other, out SKRect peer) ? (sum.Moment + (double)peer.MidY * link.Flow.Weight, sum.Mass + link.Flow.Weight) : sum);
                return mass > 0d ? moment / mass : placed.TryGetValue(key, out SKRect own) ? own.MidY : box.MidY;
            })];
            double top = box.MidY - used / 2d;
            foreach (Key key in ordered) {
                double bottom = top + weights[key] * scale;
                placed[key] = new(left, (float)top, left + node, (float)bottom);
                top = bottom + spacing;
            }
        }

        HashMap<Key, SKPoint> Ends(bool outgoing) => toHashMap(nodes.SelectMany(key => {
            SKRect rect = placed[key];
            (Flow Flow, Key Other)[] ordered = [.. Linked(key, outgoing).OrderBy(link => placed[link.Other].MidY)];
            return ordered.Zip(SuperEnumerable.Scan(ordered, (double)rect.Top, (at, link) => at + link.Flow.Weight * scale),
                (link, at) => (link.Flow.Key, new SKPoint(outgoing ? rect.Right : rect.Left, (float)at)));
        }));
    }

    public static Fin<Network> Chord(PlotPlane.Polar plane, Seq<Flow> flows, Fraction gap, Fraction inner, Option<Seq<Key>> groups = default) {
        if (flows.IsEmpty && groups.IsNone) return new Network([], []);
        Seq<Key> keys = groups.IfNone(() => flows.Bind(static flow => Seq(flow.Source, flow.Target)).Distinct().Strict());
        HashMap<Key, int> index = toHashMap(keys.Map(static (key, at) => (key, at)).DistinctBy(static held => held.key));
        return Fault.Unless(!keys.HasDuplicates(), SkiaReason.Repeated, keys).Bind(_ =>
            flows.Traverse(flow => (index.Find(flow.Source), index.Find(flow.Target))
                .Apply((row, column) => (Row: row, Column: column, flow.Weight)).As().ToFin(Fault.Of(SkiaReason.Missing, flow.Key))).As()
                .Bind(edges => ChordLayout(plane, keys, edges, gap, inner)));
    }

    public static Fin<Network> Chord(PlotPlane.Polar plane, Seq<Key> groups, Matrix<float> matrix, Fraction gap, Fraction inner)
        => Fault.Unless(matrix.RowCount == groups.Count && matrix.ColumnCount == groups.Count
            && matrix.ForAll(static cell => float.IsFinite(cell) && cell >= 0f), SkiaReason.Range, (groups.Count, matrix.RowCount, matrix.ColumnCount))
            .Bind(_ => ChordLayout(plane, groups, matrix.EnumerateIndexed(Zeros.AllowSkip)
                .Select(static cell => (Row: cell.Item1, Column: cell.Item2, Weight: cell.Item3)), gap, inner));

    private static Fin<Network> ChordLayout(PlotPlane.Polar plane, Seq<Key> groups, IEnumerable<(int Row, int Column, float Weight)> weights, Fraction gap, Fraction inner) {
        int count = groups.Count;
        ILookup<int, (int Column, double Weight)> byRow = weights.Where(static cell => cell.Weight > 0f)
            .SelectMany(static cell => cell.Row == cell.Column ? Seq(cell) : Seq(cell, (Row: cell.Column, Column: cell.Row, Weight: 0f)))
            .GroupBy(static cell => (cell.Row, cell.Column)).OrderBy(static cells => cells.Key.Column)
            .ToLookup(static cells => cells.Key.Row, static cells => (cells.Key.Column, cells.Sum(static cell => (double)cell.Weight)));
        double[] totals = [.. Enumerable.Range(0, count).Select(row => byRow[row].Sum(static cell => cell.Weight))];
        double total = totals.Sum();
        double space = 1d - count * (double)(float)gap;
        return from _ in Fault.Unless(space > 0d && total is > 0d and <= float.MaxValue, SkiaReason.Range, (count, gap, total))
               from unique in Fault.Unless(!groups.HasDuplicates(), SkiaReason.Repeated, groups)
               select Laid(space / total);

        Network Laid(double share) {
            float radius = (float)inner;
            float low = plane.Value(PhysicalAxis.Vertical, radius);
            float high = plane.Value(PhysicalAxis.Vertical, 1f);
            double[] starts = [.. SuperEnumerable.Scan(totals, 0d, (at, row) => at + row * share + (float)gap)];
            HashMap<(int Row, int Column), (float Low, float High, double Weight)> slices = toHashMap(
                from row in Enumerable.Range(0, count)
                let cells = byRow[row]
                from cell in cells.Zip(SuperEnumerable.Scan(cells, starts[row], (at, held) => at + held.Weight * share))
                select ((row, cell.First.Column), ((float)cell.Second, (float)(cell.Second + cell.First.Weight * share), cell.First.Weight)));
            return new Network(
                groups.Map((key, index) => (Key: key, Start: starts[index], Weight: totals[index])).Choose(layout => {
                    double end = layout.Start + layout.Weight * share;
                    return Figure.Region.Spanning(plane.Value(PhysicalAxis.Horizontal, (float)layout.Start), plane.Value(PhysicalAxis.Horizontal, (float)end), low, high)
                        .Map(region => new Arranged(layout.Key, new Vector2(plane.Value(PhysicalAxis.Horizontal, (float)((layout.Start + end) / 2d)), high),
                            (float)layout.Weight, region));
                }).Strict(),
                toSeq(from cell in slices.AsIterable().Where(static cell => cell.Key.Row <= cell.Key.Column).OrderBy(static cell => cell.Key)
                      let source = cell.Value
                      let self = cell.Key.Row == cell.Key.Column
                      let target = slices[(cell.Key.Column, cell.Key.Row)]
                      let outline = plane.Valued(self
                          ? [new(source.Low, radius), new(source.High, radius), .. Bend(source.High, source.Low, radius)]
                          : [new(source.Low, radius), new(source.High, radius), .. Bend(source.High, target.Low, radius),
                              new(target.Low, radius), new(target.High, radius), .. Bend(target.High, source.Low, radius)])
                      let ordinal = (long)cell.Key.Row * count + cell.Key.Column
                      let key = ordinal <= uint.MaxValue ? (Key)new Key.Ordinal((uint)ordinal) : new Key.Path([new Key.Ordinal((uint)cell.Key.Row), new Key.Ordinal((uint)cell.Key.Column)])
                      select new Arranged(key, outline[0], (float)(source.Weight + (self ? 0d : target.Weight)), new Figure.Path(outline) { Closed = true })).Strict());
        }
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
        => Fault.Unless(float.IsFinite(inner) && float.IsFinite(outer) && inner >= 0f && outer >= 0f, SkiaReason.Range, (inner, outer)).Map(_ => {
            float half = inner / 2f;
            return toSeq(SuperEnumerable.TraverseDepthFirst((Node: root, Rect: frame.Box), held =>
                held.Rect is { Width: > 0f, Height: > 0f }
                    ? held.Node.Members.Filter(static member => member.Weight > 0f).OrderByDescending(static member => member.Weight).ToArray() switch {
                        [] => [],
                        var items => Squarified(items, Deflated(held.Rect, outer - half)).Map(section => (section.Node, Rect: Deflated(section.Rect, half))),
                    }
                    : [])).Choose(held => Arranged.Rectangle(frame, held.Node.Key, held.Node.Weight, held.Rect));
        });

    public static Network Tree(PlotFrame frame, Hierarchy root, Option<PhysicalAxis> along = default) {
        PhysicalAxis axis = along.IfNone(PhysicalAxis.Vertical);
        Seq<(Hierarchy Node, Key.Path Path, Option<Key.Path> Parent)> nodes = toSeq(SuperEnumerable.TraverseDepthFirst(
            (Node: root, Path: new Key.Path([]), Parent: Option<Key.Path>.None), static held => held.Node.Members.Map((child, index) => (
                child, new Key.Path(held.Path.Segments.Add(new Key.Ordinal((uint)index))), Some(held.Path))))).Strict();
        ILookup<Key.Path, SEquatableEdge<Key.Path>> links = nodes.Choose(node => node.Parent.Map(parent => new SEquatableEdge<Key.Path>(parent, node.Path)))
            .ToLookup(static link => link.Source);
        BidirectionalGraph<Key.Path, SEquatableEdge<Key.Path>> graph = nodes.Map(static node => node.Path).ToBidirectionalGraph(path => links[path], allowParallelEdges: false);
        SimpleTreeLayoutAlgorithm<Key.Path, SEquatableEdge<Key.Path>, BidirectionalGraph<Key.Path, SEquatableEdge<Key.Path>>> layout = new(
            graph, nodes.ToDictionary(static node => node.Path, static _ => new GraphShape.Size()), new SimpleTreeLayoutParameters {
                Direction = axis == PhysicalAxis.Horizontal ? LayoutDirection.LeftToRight : LayoutDirection.TopToBottom,
                LayerGap = 1d,
                VertexGap = 1d,
                SpanningTreeGeneration = SpanningTreeGeneration.BFS,
            });
        layout.Compute();
        IDictionary<Key.Path, GraphShape.Point> positions = layout.VerticesPositions;
        SKRect box = frame.Box;
        (double left, double right, double top, double bottom) = (positions.Values.Min(static at => at.X), positions.Values.Max(static at => at.X),
            positions.Values.Min(static at => at.Y), positions.Values.Max(static at => at.Y));
        HashMap<Key.Path, Vector2> plotted = toHashMap(toSeq(positions).Choose(held => frame.Valued(new SKPoint(
            right > left ? (float)double.Lerp(box.Left, box.Right, (held.Value.X - left) / (right - left)) : axis == PhysicalAxis.Horizontal ? box.Left : box.MidX,
            bottom > top ? (float)double.Lerp(box.Top, box.Bottom, (held.Value.Y - top) / (bottom - top)) : axis == PhysicalAxis.Horizontal ? box.MidY : box.Top))
            .Map(at => (held.Key, at))));
        Interpolation curve = axis == PhysicalAxis.Horizontal ? Interpolation.BumpX : Interpolation.BumpY;
        return new Network(
            nodes.Choose(node => plotted.Find(node.Path).Map(at => new Arranged(node.Node.Key, at, node.Node.Weight, new Figure.Points([at])))),
            nodes.Choose(node => from parent in node.Parent.Bind(plotted.Find)
                                 from at in plotted.Find(node.Path)
                                 select new Arranged(node.Node.Key, at, node.Node.Weight, new Figure.Path([parent, at]) { Interpolation = curve })));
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
        SKRect box = frame.Box;
        return (box is { Width: > 0f, Height: > 0f } ? Sited(frame, sites) : []) switch {
            [] => [],
            [var sole] => Arranged.Rectangle(frame, new Key.Ordinal((uint)sole.Index), box.Width * box.Height, box).ToSeq(),
            var sited => Clipped(sited),
        };

        Seq<Arranged> Clipped(Seq<(Coordinate At, int Index)> sited) {
            Coordinate[] placed = [.. sited.Map(static site => site.At)];
            Envelope bounds = new(box.Left, box.Right, box.Top, box.Bottom);
            Envelope extent = DelaunayTriangulationBuilder.Envelope(placed);
            extent.ExpandToInclude(bounds);
            RingClipper clipper = new(bounds);
            HashMap<Coordinate, int> owners = toHashMap(sited);
            VoronoiDiagramBuilder diagram = new() { ClipEnvelope = extent };
            diagram.SetSites(placed);
            return toSeq(diagram.GetSubdivision().GetVoronoiDiagram(GeometryFactory.Default).Geometries.OfType<Polygon>())
                .Choose(cell => cell.UserData is Coordinate at
                    ? owners.Find(at).Bind(owner => clipper.Clip(cell.Shell.Coordinates) switch {
                        [_, _, _, _, ..] ring => Celled(frame, (uint)owner, cell.Factory.CreatePolygon(ring)),
                        _ => None,
                    })
                    : None).Strict();
        }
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
        => cell.Paths.Head.Bind(path => {
            Point center = cell.Centroid;
            return Arranged.Outlined(frame, new Key.Ordinal(key), (float)(cell is Polygon ? cell.Area : cell.Length), new SKPoint((float)center.X, (float)center.Y), path);
        });
}
