using System.Collections.Generic;
using System.Numerics;
using GraphShape.Algorithms.Layout;
using QuikGraph;
using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Hierarchy {
    public Key Key { get; }
    public float Weight { get; }
    public Seq<Hierarchy> Members { get; }

    private Hierarchy(Key key, float weight, Seq<Hierarchy> members) => (Key, Weight, Members) = (key, weight, members);

    public static Fin<Hierarchy> Leaf(Key key, float weight)
        => Fault.Unless(float.IsFinite(weight) && weight >= 0f, SkiaReason.Range, weight).Map(_ => new Hierarchy(key, Samples.Canonical(weight), []));

    public static Hierarchy Group(Key key, Seq<Hierarchy> members) => new(key, members.Sum(static member => member.Weight), members);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
