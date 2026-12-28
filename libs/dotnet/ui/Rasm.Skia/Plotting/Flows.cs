using System.Collections.Generic;
using System.Numerics;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using QuikGraph;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Traversals;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Flow {
    public Key Key { get; }
    public Key Source { get; }
    public Key Target { get; }
    public float Weight { get; }

    private Flow(Key key, Key source, Key target, float weight) => (Key, Source, Target, Weight) = (key, source, target, weight);

    [MethodShape]
    public static Fin<Flow> Validated(Key key, Key source, Key target, float weight)
        => Fault.Unless(float.IsFinite(weight) && weight >= 0f && source != target, SkiaReason.Range, (source, target, weight))
            .Map(_ => new Flow(key, source, target, Samples.Canonical(weight)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Flows {
    public static Fin<Network> Sankey(PlotFrame frame, Seq<Flow> flows, Fraction width, Fraction gap) {
        BidirectionalGraph<Key, TaggedEdge<Key, Flow>> graph = flows.Map(static flow =>
            new TaggedEdge<Key, Flow>(flow.Source, flow.Target, flow)).ToBidirectionalGraph<Key, TaggedEdge<Key, Flow>>();
        return flows switch {
            { IsEmpty: true } => new Network([], []),
            _ => (graph.Layers(static cycle => Fault.Of(SkiaReason.Order, cycle)), Fault.Unless(!flows.HasDuplicates(static flow => flow.Key), SkiaReason.Repeated, flows.Count))
                .Apply(static (layers, _) => toHashMap(layers.Map(static (layer, rank) => layer.Map(key => (key, rank))).Flatten())).As()
                .Map(ranks => Ranked(frame, flows, graph, [.. graph.Vertices.GroupBy(key => ranks[key]).OrderBy(static rank => rank.Key).Select(static rank => rank.ToArray())],
                    (float)width, (float)gap)),
        };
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
                    return Figure.Region.Spanning(new SKRect(plane.Value(PhysicalAxis.Horizontal, (float)layout.Start), low, plane.Value(PhysicalAxis.Horizontal, (float)end), high))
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
