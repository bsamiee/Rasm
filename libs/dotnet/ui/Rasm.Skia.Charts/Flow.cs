using System.Collections.Generic;
using System.Numerics;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using QuikGraph;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Traversals;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Flow {
    public Key Key { get; init; }
    public Key Source { get; }
    public Key Target { get; }
    public float Weight { get; }

    private Flow(Key source, Key target, float weight) => (Key, Source, Target, Weight) = (Key.Composed(source, target), source, target, weight);

    [MethodShape]
    public static Fin<Flow> Validated(Key source, Key target, float weight)
        => Fault.Unless(float.IsFinite(weight) && weight >= 0f, ChartReason.Range, (source.Identifier, target.Identifier, weight))
            .Map(_ => new Flow(source, target, weight + 0f));

    public static Fin<Seq<Flow>> Between(Seq<Key> groups, Matrix<float> weights)
        => Fault.Unless(weights.RowCount == groups.Count && weights.ColumnCount == groups.Count, ChartReason.Uneven, (groups.Count, weights.RowCount, weights.ColumnCount))
            .Bind(_ => toSeq(weights.EnumerateIndexed(Zeros.AllowSkip)).Traverse(cell => Validated(groups[cell.Item1], groups[cell.Item2], cell.Item3)).As());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Flows {

    // --- [SANKEY]

    internal static Fin<Marks> Sankey(PlotFrame frame, Seq<Flow> flows, float width, float gap, PhysicalAxis along) {
        BidirectionalGraph<Key, TaggedEdge<Key, Flow>> graph = flows.Map(static flow =>
            new TaggedEdge<Key, Flow>(flow.Source, flow.Target, flow)).ToBidirectionalGraph<Key, TaggedEdge<Key, Flow>>();
        return flows.IsEmpty
            ? (Marks)Seq<Observation>()
            : from distinct in Fault.Unless(!(flows.Map(static flow => flow.Key) + toSeq(graph.Vertices)).HasDuplicates(), ChartReason.Repeated, flows.Count)
              from layers in graph.Layers(static cycle => Fault.Of(ChartReason.Cyclic, cycle), CancellationToken.None)
              let order = graph.Vertices.Index().ToDictionary(static vertex => vertex.Item, static vertex => vertex.Index)
              select (Marks)Ranked(frame, flows, graph, [.. layers.Map(layer => layer.OrderBy(key => order[key]).ToArray())], width, gap, along);
    }

    private static Seq<Observation> Ranked(PlotFrame frame, Seq<Flow> flows, BidirectionalGraph<Key, TaggedEdge<Key, Flow>> graph, Key[][] ranks, float width, float gap, PhysicalAxis along) {
        SKRect box = frame.Box;
        PhysicalAxis across = along.Cross;
        float breadth = across.Of(box.Size);
        Key[] nodes = [.. ranks.SelectMany(static rank => rank)];
        Dictionary<Key, double> weights = nodes.ToDictionary(static key => key, key => double.Max(
            graph.InEdges(key).Sum(static edge => (double)edge.Tag.Weight), graph.OutEdges(key).Sum(static edge => (double)edge.Tag.Weight)));
        float node = width * along.Of(box.Size) / ranks.Length;
        double spacing = gap * (double)breadth / int.Max(1, ranks.Max(static rank => rank.Length) - 1);
        double[] totals = System.Array.ConvertAll(ranks, rank => rank.Sum(key => weights[key]));
        double scale = totals.Select((mass, rank) => mass > 0d ? (breadth - (ranks[rank].Length - 1) * spacing) / mass : double.PositiveInfinity)
            .Min() is < double.PositiveInfinity and var fitted ? fitted : 0d;
        Seq<int> order = toSeq(Range(0, ranks.Length)).Strict();
        HashMap<Key, SKRect> placed = order.FoldBack(order.Fold(HashMap<Key, SKRect>(), (known, rank) => Place(known, rank, outgoing: false)),
            (known, rank) => Place(known, rank, outgoing: true));

        (HashMap<Key, SKPoint> leaving, HashMap<Key, SKPoint> entering) = (Ends(outgoing: true), Ends(outgoing: false));
        Interpolation interpolation = along == PhysicalAxis.Horizontal ? Interpolation.BumpX : Interpolation.BumpY;
        return flows.Map(flow => (Flow: flow, From: leaving[flow.Key], To: entering[flow.Key], Thickness: (SKPoint)across.With(Vector2.Zero, (float)(flow.Weight * scale))))
                .Choose(held => frame.Valued([held.From, held.To, held.To + held.Thickness, held.From + held.Thickness]).Map(link =>
                    new Observation(held.Flow.Key, new Figure.Path(link) { Closed = true, Interpolation = interpolation }) {
                        At = Vector2.Lerp(link[0], link[3], 0.5f), Value = (double)held.Flow.Weight, Joins = (held.Flow.Source, held.Flow.Target),
                    }))
            + toSeq(nodes).Choose(key => Observation.Rectangle(frame, key, (float)double.Min(weights[key], float.MaxValue), placed[key]));

        IEnumerable<(Flow Flow, Key Other)> Linked(Key key, bool outgoing) => outgoing
            ? graph.OutEdges(key).Select(static edge => (edge.Tag, edge.Target)) : graph.InEdges(key).Select(static edge => (edge.Tag, edge.Source));

        float Middle(SKRect rect) => across.Of(new Vector2(rect.MidX, rect.MidY));

        HashMap<Key, SKRect> Place(HashMap<Key, SKRect> known, int rank, bool outgoing) {
            double used = totals[rank] * scale + (ranks[rank].Length - 1) * spacing;
            float start = float.Lerp(along.Of(box.Location), along.End(box) - node, ranks.Length is 1 ? 0.5f : rank / (ranks.Length - 1f));
            SKRect strip = along.Spanned(box, start, node);
            Seq<Key> ordered = toSeq(ranks[rank].OrderBy(key => {
                (double moment, double mass) = Linked(key, outgoing).Aggregate((Moment: 0d, Mass: 0d), (sum, link) =>
                    (sum.Moment + (double)Middle(known[link.Other]) * link.Flow.Weight, sum.Mass + link.Flow.Weight));
                return mass > 0d ? moment / mass : Middle(known.Find(key).IfNone(box));
            })).Strict();
            return known.AddOrUpdateRange(ordered.Offsets(Middle(box) - used / 2d, (at, key) => at + weights[key] * scale + spacing,
                (key, at) => (key, across.Spanned(strip, (float)at, (float)(weights[key] * scale)))));
        }

        HashMap<Key, SKPoint> Ends(bool outgoing) => toHashMap(nodes.SelectMany(key => {
            SKRect rect = placed[key];
            Vector2 edge = outgoing ? along.With(rect.Location, along.End(rect)) : rect.Location;
            return toSeq(Linked(key, outgoing).OrderBy(link => Middle(placed[link.Other]))).Strict().Offsets((double)across.Of(rect.Location), (at, link) => at + link.Flow.Weight * scale,
                (link, at) => (link.Flow.Key, (SKPoint)across.With(edge, (float)at)));
        }));
    }

    // --- [CHORD]

    internal static Fin<Marks> Chord(PlotFrame frame, Seq<Flow> flows, Option<Seq<Key>> groups, Option<Fraction> gap, Fraction inner) {
        Seq<Key> keys = groups.IfNone(() => flows.Bind(static flow => Seq(flow.Source, flow.Target)).Distinct()).Strict();
        HashMap<Key, int> places = toHashMap(keys.Map(static (key, at) => (key, at)));
        return keys.IsEmpty
            ? (Marks)Seq<Observation>()
            : from unique in Fault.Unless(places.Count == keys.Count, ChartReason.Repeated, keys)
              from edges in flows.Traverse(flow => (places.Find(flow.Source), places.Find(flow.Target))
                  .Apply((row, column) => (Row: row, Column: column, flow.Weight)).As().ToFin(Fault.Of(ChartReason.Missing, flow.Key.Identifier))).As()
              let rows = edges.Filter(static edge => edge.Weight > 0f)
                  .Bind(static edge => edge.Row == edge.Column ? Seq(edge) : Seq(edge, (Row: edge.Column, Column: edge.Row, Weight: 0f)))
                  .AggregateBy(static cell => (cell.Row, cell.Column), 0d, static (weight, cell) => weight + cell.Weight).OrderBy(static cell => cell.Key.Column)
                  .ToLookup(static cell => cell.Key.Row, static cell => (cell.Key.Column, Weight: cell.Value))
              let totals = keys.Map((_, row) => rows[row].Sum(static cell => cell.Weight)).Strict()
              let total = totals.Sum(static row => row)
              let thickness = (float)inner.Complement
              let spacing = gap.Map(static stated => (double)(float)stated).IfNone(thickness / (double.Tau + keys.Count * thickness))
              let space = 1d - keys.Count * spacing
              from spaced in Fault.Unless(space > 0d && total is > 0d and <= float.MaxValue, ChartReason.Range, (keys.Count, gap, total))
              select (Marks)Ringed(frame, keys, rows, totals, space / total, spacing, (float)inner);
    }

    private static Seq<Observation> Ringed(PlotFrame frame, Seq<Key> groups, ILookup<int, (int Column, double Weight)> rows, Seq<double> totals, double share, double gap, float radius) {
        PlotPlane plane = frame.Plane;
        SKRect box = frame.Box;
        float diameter = float.Max(box.Width, box.Height);
        (float inside, float rim) = (plane.Value(PhysicalAxis.Vertical, radius), plane.Value(PhysicalAxis.Vertical, 1f));
        Seq<(double Start, double End, double Weight)> arcs = totals.Offsets(0d, (at, row) => at + row * share + gap, (row, at) => (at, at + row * share, row)).Strict();
        HashMap<(int Row, int Column), (float Low, float High, double Weight)> slices = toHashMap(arcs.Map((arc, row) =>
            toSeq(rows[row]).Offsets(arc.Start, (at, cell) => at + cell.Weight * share,
                (cell, at) => ((Row: row, cell.Column), ((float)at, (float)(at + cell.Weight * share), cell.Weight)))).Flatten());
        return toSeq(slices.AsIterable().Where(static cell => cell.Key.Row <= cell.Key.Column).OrderBy(static cell => cell.Key)).Map(cell => {
            (Key from, Key to) = (groups[cell.Key.Row], groups[cell.Key.Column]);
            (float low, float high, double weight) = cell.Value;
            (float oppositeLow, float oppositeHigh, double oppositeWeight) = slices[(cell.Key.Column, cell.Key.Row)];
            Seq<Vector2> outline = plane.Valued(from == to
                ? [new(low, radius), new(high, radius), .. Bend(high, low)]
                : [new(low, radius), new(high, radius), .. Bend(high, oppositeLow),
                    new(oppositeLow, radius), new(oppositeHigh, radius), .. Bend(oppositeHigh, low)]);
            return new Observation(Key.Composed(from, to), new Figure.Path(outline) { Closed = true }) {
                At = outline[0], Value = weight + (from == to ? 0d : oppositeWeight), Joins = (from, to),
            };
        }) + groups.Zip(arcs).Choose(held => {
            (Key key, (double start, double end, double weight)) = held;
            return Figure.Region.Spanning(new SKRect(plane.Value(PhysicalAxis.Horizontal, (float)start), inside, plane.Value(PhysicalAxis.Horizontal, (float)end), rim))
                .Map(region => new Observation(key, region) { At = new Vector2(plane.Value(PhysicalAxis.Horizontal, (float)((start + end) / 2d)), rim), Value = weight });
        });

        IEnumerable<Vector2> Bend(float from, float to) {
            Vector2 At(float turn) => Vector2.Transform(new Vector2(radius, 0f), Matrix3x2.CreateRotation(turn * MathF.Tau));
            (Vector2 start, Vector2 end) = (At(from), At(to));
            int steps = int.Max(2, int.CreateSaturating(float.Ceiling(float.Sqrt((start + end).Length() * diameter) * 0.5f)));
            return Enumerable.Range(1, steps - 1)
                .Select(step => step / (float)steps)
                .Select(along => (1f - along) * (1f - along) * start + along * along * end)
                .Select(static at => new Vector2(Euclid.Modulus(MathF.Atan2(at.Y, at.X) / MathF.Tau, 1f), at.Length()));
        }
    }
}
