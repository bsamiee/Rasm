using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Layout;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Hierarchies {
    public static Fin<Seq<Arranged>> Treemap(PlotFrame frame, Hierarchy root, float inner = 0f, float outer = 0f)
        => Fault.Unless(float.IsFinite(inner) && float.IsFinite(outer) && inner >= 0f && outer >= 0f, UIReason.Range, (inner, outer)).Map(_ => {
            float half = inner / 2f;
            return toSeq(SuperEnumerable.TraverseDepthFirst((Node: root, Rect: frame.Box), held =>
                Squarified([.. held.Node.Members.Filter(static member => member.Weight > 0f).OrderByDescending(static member => member.Weight)], Deflated(held.Rect, outer - half))
                    .Map(section => (section.Node, Rect: Deflated(section.Rect, half)))))
                .Choose(held => Arranged.Rectangle(frame, held.Node.Key, held.Node.Weight, held.Rect));
        });

    public static Network Tree(PlotFrame frame, Hierarchy root) {
        Branch trunk = Branch.Of(root);
        SKRect box = frame.Box;
        (float low, float high, int deepest) = (trunk.Contour.Min(static depth => depth.Left) + trunk.Drift, trunk.Contour.Max(static depth => depth.Right) + trunk.Drift, trunk.Contour.Count - 1);
        SKPoint Placed(Vector2 at) => new(box.Left + (high > low ? (at.X - low) / (high - low) : 0.5f) * box.Width, box.Top + (deepest > 0 ? at.Y / deepest : 0f) * box.Height);
        Seq<(Hierarchy Node, Vector2 At, Option<Vector2> From)> spots = toSeq(SuperEnumerable.TraverseDepthFirst((Branch: trunk, At: Vector2.Zero, From: Option<Vector2>.None), static held =>
            held.Branch.Members.Map(member => (member.Branch, held.At + new Vector2(member.Offset, 1f), Some(held.At))))).Map(static held => (held.Branch.Node, held.At, held.From)).Strict();
        return new Network(
            spots.Choose(spot => frame.Valued(Placed(spot.At)).Map(at => new Arranged(spot.Node.Key, at, spot.Node.Weight, new Figure.Points([at])))),
            spots.Choose(spot => spot.From.Bind(from => frame.Valued([Placed(from), Placed(spot.At)]).Map(static values => toSeq(values)))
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
        double scale = (double)rect.Width * rect.Height / items.Sum(static item => (double)item.Weight);
        double[] sums = [.. SuperEnumerable.Scan(items, 0d, (sum, item) => sum + item.Weight * scale)];
        double Area(int from, int count) => sums[from + count] - sums[from];
        return toSeq(LanguageExt.List.unfold((Start: 0, Space: rect), held =>
            from space in Some(held.Space)
            where held.Start < items.Length && space.Width > 0f && space.Height > 0f
            let along = space.Width >= space.Height ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical
            let side = (double)along.Cross.Of(space.Size)
            let worst = fun((int count) => {
                (double sum, double square) = (Area(held.Start, count), side * side);
                return double.Max(square * Area(held.Start, 1) / (sum * sum), sum * sum / (square * Area(held.Start + count - 1, 1)));
            })
            let taken = Enumerable.Range(1, items.Length - held.Start).TakeWhile(count => count is 1 || worst(count) <= worst(count - 1)).Last()
            let thickness = Area(held.Start, taken) / side
            let strip = along.Spanned(space, along.Of(space.Location), (float)thickness)
            select (toSeq(Enumerable.Range(0, taken)).Map(index => (items[held.Start + index], along.Cross.Spanned(strip, along.Cross.Of(space.Location) + (float)(Area(held.Start, index) / thickness), (float)(Area(held.Start + index, 1) / thickness)))),
                (held.Start + taken, along.Spanned(space, along.Of(space.Location) + (float)thickness, along.Of(space.Size) - (float)thickness))))).Flatten();
    }

    private static SKRect Deflated(SKRect rect, float by) {
        SKRect inset = SKRect.Inflate(rect, -by, -by);
        return new SKRect(float.Min(inset.Left, rect.MidX), float.Min(inset.Top, rect.MidY), float.Max(inset.Right, rect.MidX), float.Max(inset.Bottom, rect.MidY));
    }
}
