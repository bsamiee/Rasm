using System.Collections.Generic;
using System.Numerics;
using System.Numerics.Tensors;
using GraphShape.Algorithms;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Flow {
    private Flow(Key key, Key source, Key target, float weight) => (Key, Source, Target, Weight) = (key, source, target, weight);

    public Key Key { get; }
    public Key Source { get; }
    public Key Target { get; }
    public float Weight { get; }

    public static Fin<Flow> Validated(Key key, Key source, Key target, float weight)
        => Fault.Unless(float.IsFinite(weight) && weight >= 0f && source != target, UIReason.Range, (source, target, weight)).Map(_ => new Flow(key, source, target, weight));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Flows {
    private const int Relaxations = 6;

    public static Fin<Network> Sankey(PlotFrame frame, Seq<Flow> flows, Fraction width, Fraction gap) {
        BidirectionalGraph<Key, TaggedEdge<Key, Flow>> graph = flows.Map(static flow => new TaggedEdge<Key, Flow>(flow.Source, flow.Target, flow)).ToBidirectionalGraph<Key, TaggedEdge<Key, Flow>>();
        return flows.IsEmpty
            ? new Network([], [])
            : (Fault.Unless(graph.IsDirectedAcyclicGraph(), UIReason.Order, flows.Count), Fault.Unless(!flows.HasDuplicates(static flow => flow.Key), UIReason.Repeated, flows.Count))
                .Apply(static (_, _) => unit).As().Map(_ => Ranked(frame, flows, graph, (float)width, (float)gap));
    }

    private static Network Ranked(PlotFrame frame, Seq<Flow> flows, BidirectionalGraph<Key, TaggedEdge<Key, Flow>> graph, float width, float gap) {
        LayeredTopologicalSortAlgorithm<Key, TaggedEdge<Key, Flow>> layers = new(graph);
        layers.Compute();
        Key[][] ranks = [.. graph.Vertices.GroupBy(key => layers.LayerIndices[key]).OrderBy(static rank => rank.Key).Select(static rank => rank.ToArray())];
        Dictionary<Key, (int Column, int Slot)> placed = ranks.SelectMany(static (rank, column) => rank.Select((key, slot) => (Key: key, At: (column, slot)))).ToDictionary(static held => held.Key, static held => held.At);
        Station[][] columns = System.Array.ConvertAll(ranks, rank => System.Array.ConvertAll(rank, key => new Station(
            key, [.. graph.OutEdges(key).Select(edge => new Link(edge.Tag, placed[edge.Target]))], [.. graph.InEdges(key).Select(edge => new Link(edge.Tag, placed[edge.Source]))])));
        SKRect box = frame.Box;
        (float node, float spacing) = (width * box.Width / columns.Length, gap * box.Height / float.Max(1f, columns.Max(static column => column.Length) - 1));
        (float left, float stride) = columns.Length is 1 ? (box.Left + (box.Width - node) / 2f, 0f) : (box.Left, (box.Width - node) / (columns.Length - 1));
        float scale = columns.Select(column => (Total: column.Sum(static station => station.Value), Space: box.Height - (column.Length - 1) * spacing))
            .Where(static column => column.Total > 0f).Select(static column => column.Space / column.Total).DefaultIfEmpty(0f).Min();

        float Middle(ImmutableArray<float[]> tops, (int Column, int Slot) at) => tops[at.Column][at.Slot] + columns[at.Column][at.Slot].Value * scale / 2f;

        float[] Collided(Station[] column, float[] wanted) {
            int[] order = [.. Enumerable.Range(0, wanted.Length).OrderBy(slot => wanted[slot])];
            float[] pushed = [.. SuperEnumerable.Scan(order, (box.Top, Floor: box.Top), (held, slot) => {
                float top = float.Max(wanted[slot], held.Floor);
                return (top, top + column[slot].Value * scale + spacing);
            }).Skip(1).Select(static held => held.Top)];
            float[] settled = [.. SuperEnumerable.Scan(Enumerable.Range(1, order.Length), (Top: box.Bottom, Ceiling: box.Bottom), (held, back) => {
                float top = float.Min(pushed[^back], held.Ceiling - column[order[^back]].Value * scale);
                return (top, top - spacing);
            }).Skip(1).Select(static held => held.Top)];
            System.Array.Reverse(order);
            System.Array.Sort(order, settled);
            return settled;
        }

        ImmutableArray<float[]> Toward(ImmutableArray<float[]> tops, int column, Func<Station, Link[]> linked, float alpha)
            => tops.SetItem(column, Collided(columns[column], [.. columns[column].Select((station, slot) => (Links: linked(station), Weight: linked(station).Sum(static link => link.Flow.Weight)) switch {
                (var links, > 0f and var weight) => tops[column][slot] + alpha * (links.Sum(link => Middle(tops, link.At) * link.Flow.Weight) / weight - Middle(tops, (column, slot))),
                _ => tops[column][slot],
            })]));

        ImmutableArray<float[]> tops = Enumerable.Range(0, Relaxations).Aggregate(
            columns.Select(column => (float[])[.. SuperEnumerable.Scan(column, box.Top, (top, station) => top + station.Value * scale + spacing).Take(column.Length)]).ToImmutableArray(),
            (held, iteration) => {
                float alpha = MathF.Pow(0.99f, iteration);
                return Enumerable.Range(0, columns.Length).Aggregate(
                    Enumerable.Range(1, columns.Length).Aggregate(held, (state, back) => Toward(state, columns.Length - back, static station => station.Leaving, alpha)),
                    (state, column) => Toward(state, column, static station => station.Entering, alpha));
            });

        Dictionary<Key, SKPoint> Ends(Func<Station, Link[]> linked, float side)
            => columns.SelectMany((column, rank) => column.SelectMany((station, slot) => {
                Link[] sorted = [.. linked(station).OrderBy(link => Middle(tops, link.At))];
                return sorted.Zip(SuperEnumerable.Scan(sorted, 0f, static (sum, link) => sum + link.Flow.Weight), (link, offset) => (link.Flow.Key, At: new SKPoint(left + rank * stride + side, tops[rank][slot] + offset * scale)));
            })).ToDictionary(static held => held.Key, static held => held.At);

        (Dictionary<Key, SKPoint> leaving, Dictionary<Key, SKPoint> entering) = (Ends(static station => station.Leaving, node), Ends(static station => station.Entering, 0f));
        return new Network(
            toSeq(columns.SelectMany((column, rank) => column.Select((station, slot) => (Station: station, Rect: SKRect.Create(left + rank * stride, tops[rank][slot], node, station.Value * scale)))))
                .Choose(held => Arranged.Rectangle(frame, held.Station.Key, held.Station.Value, held.Rect)),
            flows.Choose(flow => {
                (SKPoint from, SKPoint to, SKPoint thickness) = (leaving[flow.Key], entering[flow.Key], new SKPoint(0f, flow.Weight * scale));
                return frame.Valued([from, to, to + thickness, from + thickness]).Map(static values => toSeq(values))
                    .Map(link => new Arranged(flow.Key, Vector2.Lerp(link[0], link[3], 0.5f), flow.Weight, new Figure.Path(link) { Closed = true, Interpolation = Interpolation.BumpX }));
            }));
    }

    private readonly record struct Link(Flow Flow, (int Column, int Slot) At);

    private sealed record Station(Key Key, Link[] Leaving, Link[] Entering) {
        internal float Value { get; } = float.Max(Leaving.Sum(static link => link.Flow.Weight), Entering.Sum(static link => link.Flow.Weight));
    }

    public static Fin<Network> Chord(PlotPlane.Polar plane, Seq<Key> groups, Matrix<float> matrix, Fraction gap, Fraction inner) {
        int count = groups.Count;
        float[][] cells = matrix.ToRowArrays();
        float[] totals = System.Array.ConvertAll(cells, static row => TensorPrimitives.Sum<float>(row));
        float total = TensorPrimitives.Sum<float>(totals);
        return Fault.Unless(matrix.RowCount == count && matrix.ColumnCount == count && matrix.ForAll(static cell => float.IsFinite(cell) && cell >= 0f) && total > 0f && count * (float)gap < 1f, UIReason.Range, (count, total, gap))
            .Map(_ => {
                (float share, float radius) = ((1f - count * (float)gap) / total, (float)inner);
                float[] starts = [.. SuperEnumerable.Scan(totals, 0f, (start, sum) => start + sum * share + (float)gap)];
                (float Low, float High)[][] slices = [.. cells.Zip(starts, (row, start) => ((float Low, float High)[])[.. row.Zip(SuperEnumerable.Scan(row, start, (at, cell) => at + cell * share), (cell, low) => (low, low + cell * share))])];
                return new Network(
                    groups.Choose((index, key) => {
                        float low = starts[index];
                        float high = low + totals[index] * share;
                        return Figure.Region.Spanning(plane.Value(PhysicalAxis.Horizontal, low), plane.Value(PhysicalAxis.Horizontal, high), plane.Value(PhysicalAxis.Vertical, radius), plane.Value(PhysicalAxis.Vertical, 1f))
                            .Map(region => new Arranged(key, plane.Valued([new Vector2((low + high) / 2f, 1f)])[0], totals[index], region));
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
                          select new Arranged(new Key.Ordinal((uint)(row * count + column)), outline[0], weight, new Figure.Path(outline) { Closed = true })).Strict());
            });
    }

    private static Vector2[] Bend(float from, float to, float radius) {
        (Vector2 start, Vector2 end) = (Arranged.Circled(from, radius), Arranged.Circled(to, radius));
        int steps = int.Max(2, int.CreateSaturating(MathF.Ceiling(float.RadiansToDegrees(Vector2.Distance(start, end)))));
        return [.. Enumerable.Range(1, steps - 1).Select(step => step / (float)steps).Select(along => {
            Vector2 at = (1f - along) * (1f - along) * start + along * along * end;
            return new Vector2(Euclid.Modulus(MathF.Atan2(at.Y, at.X) / MathF.Tau, 1f), at.Length());
        })];
    }
}
