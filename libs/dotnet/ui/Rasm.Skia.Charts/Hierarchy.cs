using System.Collections.Generic;
using System.Numerics;
using GraphShape.Algorithms.Layout;
using QuikGraph;
using Rasm.Editing;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Hierarchy {
    public Key Key { get; init; }
    public string Name { get; }
    public float Weight { get; }
    public Seq<Hierarchy> Members { get; private init; }

    private Hierarchy(string name, float weight, Seq<Hierarchy> members) => (Key, Name, Weight, Members) = (new Key.Named(name), name, weight, members);

    [MethodShape]
    public static Fin<Hierarchy> Leaf(string name, float weight)
        => Fault.Unless(float.IsFinite(weight) && weight >= 0f, ChartReason.Range, (name, weight)).Map(_ => new Hierarchy(name, weight + 0f, []));

    public static Hierarchy Group(string name, params Seq<Hierarchy> members)
        => new(name, members.Sum(static member => member.Weight), members.Map(member => member.Under(new Key.Named(name))).Strict());

    private Hierarchy Under(Key outer) => this with { Key = Key.Under(outer), Members = Members.Map(member => member.Under(outer)).Strict() };

    // --- [TREEMAP]

    internal Fin<Marks> Treemap(PlotFrame frame, float inner, float outer)
        => Fault.Unless(inner is >= 0f and < float.PositiveInfinity && outer is >= 0f and < float.PositiveInfinity, ChartReason.Range, (inner, outer)).Map(_ => {
            float half = inner / 2f;
            return (Marks)toSeq(SuperEnumerable.TraverseDepthFirst((Node: this, Rect: frame.Box), held =>
                held.Rect is { Width: > 0f, Height: > 0f }
                    ? held.Node.Members.Filter(static member => member.Weight > 0f).OrderByDescending(static member => member.Weight).ToArray() switch {
                        [] => [],
                        var items => Squarified(items, Deflated(held.Rect, outer - half)).Map(section => (section.Node, Rect: Deflated(section.Rect, half))),
                    }
                    : [])).Choose(held => Observation.Rectangle(frame, held.Node.Key, held.Node.Weight, held.Rect).Map(cell => cell with { Name = held.Node.Name })).Strict();
        });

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

    // --- [TREE]

    internal Seq<Observation> Tree(PlotFrame frame, PhysicalAxis along) {
        Seq<(Hierarchy Node, Key.Path Path, Option<(Hierarchy Node, Key.Path Path)> Parent)> nodes = toSeq(SuperEnumerable.TraverseDepthFirst(
            (Node: this, Path: new Key.Path([]), Parent: Option<(Hierarchy Node, Key.Path Path)>.None), static held => held.Node.Members.Map((child, index) => (
                child, new Key.Path(held.Path.Segments.Add(new Key.Ordinal((uint)index))), Some((held.Node, held.Path)))))).Strict();
        ILookup<Key.Path, SEquatableEdge<Key.Path>> links = nodes.Choose(static node => node.Parent.Map(parent => new SEquatableEdge<Key.Path>(parent.Path, node.Path)))
            .ToLookup(static link => link.Source);
        BidirectionalGraph<Key.Path, SEquatableEdge<Key.Path>> graph = nodes.Map(static node => node.Path).ToBidirectionalGraph(path => links[path], allowParallelEdges: false);
        SimpleTreeLayoutAlgorithm<Key.Path, SEquatableEdge<Key.Path>, BidirectionalGraph<Key.Path, SEquatableEdge<Key.Path>>> layout = new(
            graph, nodes.ToDictionary(static node => node.Path, static _ => new GraphShape.Size()), new SimpleTreeLayoutParameters {
                Direction = along == PhysicalAxis.Horizontal ? LayoutDirection.LeftToRight : LayoutDirection.TopToBottom,
                LayerGap = 1d,
                VertexGap = 1d,
                SpanningTreeGeneration = SpanningTreeGeneration.BFS,
            });
        layout.Compute();
        IDictionary<Key.Path, GraphShape.Point> positions = layout.VerticesPositions;
        SKRect box = frame.Box;
        (double left, double right, double top, double bottom) = (positions.Values.Min(static at => at.X), positions.Values.Max(static at => at.X),
            positions.Values.Min(static at => at.Y), positions.Values.Max(static at => at.Y));
        HashMap<Key.Path, Vector2> placed = toHashMap(toSeq(positions).Choose(held => frame.Valued(new SKPoint(
            right > left ? (float)double.Lerp(box.Left, box.Right, (held.Value.X - left) / (right - left)) : along == PhysicalAxis.Horizontal ? box.Left : box.MidX,
            bottom > top ? (float)double.Lerp(box.Top, box.Bottom, (held.Value.Y - top) / (bottom - top)) : along == PhysicalAxis.Horizontal ? box.MidY : box.Top))
            .Map(at => (held.Key, at))));
        Interpolation curve = along == PhysicalAxis.Horizontal ? Interpolation.BumpX : Interpolation.BumpY;
        return nodes.Choose(node => from parent in node.Parent
                                    from start in placed.Find(parent.Path)
                                    from end in placed.Find(node.Path)
                                    select new Observation(Key.Composed(parent.Node.Key, node.Node.Key), new Figure.Path([start, end]) { Interpolation = curve }) {
                                        At = Vector2.Lerp(start, end, 0.5f),
                                        Value = (double)node.Node.Weight,
                                        Joins = (parent.Node.Key, node.Node.Key),
                                    })
            + nodes.Choose(node => placed.Find(node.Path).Map(at => new Observation(node.Node.Key, new Figure.Points([at])) {
                Name = node.Node.Name, At = at, Value = (double)node.Node.Weight,
            }));
    }
}
