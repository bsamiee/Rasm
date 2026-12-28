using System.ComponentModel;
using System.Globalization;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Snap;
using Nanoray.Kiwi;
using QuikGraph.Collections;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Host;
using SuperLinq;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ObjectPlacement {
    public sealed record Align(Orientation Axis, float Edge, Option<float> Coordinate = default) : ObjectPlacement;

    [Description("Evens the space between objects and leaves the outer two where they are")]
    public sealed record Distribute(Orientation Axis) : ObjectPlacement;

    [Description("Sets objects one gap apart, the gap of the snapping settings unless stated")]
    public sealed record Stack(Orientation Axis, Option<int> Gap = default) : ObjectPlacement;

    public sealed record Level : ObjectPlacement;

    public sealed record Tidy : ObjectPlacement;

    public sealed record Layered : ObjectPlacement;

    public sealed record Within(RectangleF Bounds) : ObjectPlacement;

    public sealed record SnapTo(SnapSpace Snaps, double Reach = double.MaxValue) : ObjectPlacement {
        internal PointF Snapped(PointF pivot) {
            Snaps.Snap(pivot.X, pivot.Y, Reach, out double x, out double y, out _);
            return double.Hypot(x - pivot.X, y - pivot.Y) <= Reach ? new PointF((float)x, (float)y) : pivot;
        }
    }

    private static Seq<float> Sides { get; } = [0f, 0.5f, 1f];

    internal static Seq<ObjectPlacement> Usual { get; } = LayoutAxes.All.Bind(static axis => Sides.Map(ObjectPlacement (edge) => new Align(axis, edge)))
        + LayoutAxes.All.Bind(static axis => Seq<ObjectPlacement>(new Distribute(axis), new Stack(axis)))
        + Seq<ObjectPlacement>(new Level(), new Tidy(), new Layered());

    public Nomen Nomen
        => this switch {
            Align { Axis: var axis, Edge: var edge } => axis.Alignment(edge, "Align"),
            Distribute { Axis: var axis } => new Nomen($"Distribute {axis}", $"Distribute the selected objects {axis.Adverb}."),
            Stack { Axis: var axis } => new Nomen($"Stack {axis}", $"Stack the selected objects {axis.Adverb}."),
            Level => new Nomen("Level Wires", "Move the selected objects so their wires run straight."),
            Tidy => new Nomen("Tidy", "Space, align and level the selected objects by the snapping rules."),
            Layered => new Nomen("Layer", "Lay the selected objects out in data-flow layers."),
            Within => new Nomen("Frame", "Keep the selected objects inside a frame."),
            SnapTo => new Nomen("Snap", "Snap the selected objects to a snap space."),
        };

    // --- [ARRANGEMENT]

    public static Seq<(IDocumentObject Object, PointF Pivot)> Arranged(Document document, Seq<IDocumentObject> objects, Seq<ObjectPlacement> placements, SnappingSettings settings) {
        Seq<Seq<IDocumentObject>> rows = toSeq(Movable(document, objects).Filter(static row => row.Attributes.Snappable)
            .GroupBy(static row => Docked(row).IfNone(row.InstanceId))).Map(static block => toSeq(block).Strict()).Strict();
        Seq<(PointF Pivot, RectangleF Bounds)> boxes = rows
            .Map(static block => (block[0].Attributes.Pivot, block.Tail.Fold(block[0].Attributes.AggregateBounds,
                static (box, row) => RectangleF.Union(box, row.Attributes.AggregateBounds)))).Strict();
        Seq<PointF> pivots = (placements, boxes.Count) switch {
            ([], _) or (_, 0) => [],
            ([SnapTo grid], _) => boxes.Map(box => grid.Snapped(box.Pivot)),
            ([Align align], _) => Aligned(align, boxes),
            ([Distribute], <= 2) or ([Stack], 1) => boxes.Map(static box => box.Pivot),
            ([Distribute even], _) => Spaced(even.Axis, None, boxes),
            ([Stack stack], _) => Spaced(stack.Axis, stack.Gap.IfNone(stack.Axis.Gap(settings)), boxes),
            ([Within frame], _) => boxes.Map(box => InFrame(frame.Bounds, box.Pivot, box.Bounds)),
            _ => new Arrangement(document, rows, boxes, settings).Solve(placements),
        };
        return rows.Zip(pivots.Zip(boxes), static (block, move) => (Block: block, Pivot: move.First, Initial: move.Second.Pivot))
            .Filter(static move => move.Pivot != move.Initial)
            .Bind(static move => move.Block.Map((row, at) => (Object: row, Pivot: at is 0 ? move.Pivot : row.Attributes.Pivot + (move.Pivot - move.Initial)))).Strict();
    }

    internal static Seq<IDocumentObject> Movable(Document document, Seq<IDocumentObject> items) {
        Func<IDocumentObject, Seq<IDocumentObject>> contents = memoUnsafe((IDocumentObject item) => item switch {
            IPin pin => Optional(Pins.FindObject(pin, document)).Filter(target => Pins.BothAgree(pin, target)).ToSeq(),
            GroupObject group => toSeq(group.Content).Strict(),
            _ => Seq<IDocumentObject>(),
        });
        Seq<IDocumentObject> leaves = (items + Reachability.From(items, members => members.Bind(contents))).Filter(item => contents(item).IsEmpty).Strict();
        HashSet<Guid> chosen = toHashSet(leaves.Map(static item => item.InstanceId));
        HashSet<Guid> blocks = toHashSet(leaves.Choose(Docked));
        return toSeq(document.Objects.Forwards).Filter(item => chosen.Contains(item.InstanceId) || Docked(item).Exists(blocks.Contains)).Strict();
    }

    [Description("Sliders and other inputs docked to each other. Grasshopper stacks them under the top one, so they move together or not at all")]
    private static Option<Guid> Docked(IDocumentObject item) => Conversions.Present(item.CustomValues.Get("Attr.Platoon", Guid.Empty));

    private static float Alignment(Align align, Seq<(PointF Pivot, RectangleF Bounds)> boxes) {
        Seq<float> edges = boxes.Map(box => align.Axis.Edge(box.Bounds, align.Edge)).Strict();
        return float.Lerp(Enumerable.Min(edges), Enumerable.Max(edges), align.Edge);
    }

    private static Seq<PointF> Aligned(Align align, Seq<(PointF Pivot, RectangleF Bounds)> boxes) {
        float coordinate = align.Coordinate.IfNone(() => Alignment(align, boxes));
        return boxes.Map(box => align.Axis.Landed(box.Pivot, box.Bounds, align.Edge, coordinate));
    }

    private static Seq<PointF> Spaced(Orientation axis, Option<int> gap, Seq<(PointF Pivot, RectangleF Bounds)> boxes) {
        Seq<(int Index, PointF Pivot, RectangleF Bounds)> ordered = toSeq(boxes.Map(static (box, index) => (Index: index, box.Pivot, box.Bounds))
            .OrderBy(box => axis.Edge(box.Bounds, 0f))).Strict();
        double start = axis.Edge(ordered[0].Bounds, 0f);
        double spacing = gap.Match(static exact => exact,
            () => (axis.Edge(ordered[^1].Bounds, 1f) - start - ordered.Sum(row => (double)axis.Span(row.Bounds))) / (ordered.Count - 1));
        return toSeq(ordered.Zip(ordered.Scan(start, (edge, row) => edge + axis.Span(row.Bounds) + spacing))
            .OrderBy(static row => row.First.Index)
            .Select(row => axis.Landed(row.First.Pivot, row.First.Bounds, 0f, row.Second)));
    }

    private static PointF InFrame(RectangleF frame, PointF pivot, RectangleF bounds) {
        static float Fit(float low, float high) => low <= high ? float.Clamp(0f, low, high) : float.Lerp(low, high, 0.5f);
        return pivot + new PointF(Fit(frame.Left - bounds.Left, frame.Right - bounds.Right), Fit(frame.Top - bounds.Top, frame.Bottom - bounds.Bottom));
    }

    // --- [CONSTRAINTS]

    private sealed class Arrangement(Document document, Seq<Seq<IDocumentObject>> rows, Seq<(PointF Pivot, RectangleF Bounds)> boxes, SnappingSettings settings) {
        private readonly Lazy<HashMap<Guid, int>> _places = new(() => toHashMap(rows.Map(static (block, at) => block.Map(row => (row.InstanceId, at))).Flatten()));
        private readonly Seq<int> _indices = toSeq(Enumerable.Range(0, boxes.Count)).Strict();

        private static bool SeparatesHorizontally(RectangleF a, RectangleF b) => a.Right <= b.Left || (a.MiddleX < b.MiddleX && a.Right - b.Left < float.Min(a.Bottom - b.Top, b.Bottom - a.Top));

        private static (Seq<int> Order, Seq<(int A, int B)> Pairs) Horizon(
            Orientation axis, Seq<(PointF Pivot, RectangleF Bounds)> placed, Func<RectangleF, RectangleF, bool> separates) {
            Orientation across = axis.Across;
            Seq<int> order = toSeq(Enumerable.Range(0, placed.Count)
                .OrderBy(at => (axis.Edge(placed[at].Bounds, 0.5f), axis.Edge(placed[at].Bounds, 0f), at))).Strict();
            (_, Seq<(int A, int B)> pairs) = order.Fold(
                (Horizon: Map<float, Seq<int>>(), Pairs: Seq<(int A, int B)>()),
                (state, current) => {
                    RectangleF box = placed[current].Bounds;
                    (float low, float high) = (across.Edge(box, 0f), across.Edge(box, 1f));
                    Seq<int> At(float edge) => state.Horizon.FindExactOrPredecessor(edge).Map(static row => row.Value).IfNone([]);
                    Seq<(float Start, Seq<int> Owners)> covered = low < high
                        ? (low, At(low)).Cons(toSeq(state.Horizon.FindRangePairs(low, high)).Filter(row => row.Key > low && row.Key < high)).Strict()
                        : [];
                    Seq<int> blockers = covered.Bind(static row => row.Owners).Distinct().Filter(owner => separates(placed[owner].Bounds, box)).Strict();
                    HashSet<int> blocked = toHashSet(blockers);
                    Seq<(float Start, Seq<int> Owners)> spans = covered
                        .Map(row => (row.Start, row.Owners.Filter(owner => !blocked.Contains(owner)).Add(current))).Strict();
                    Map<float, Seq<int>> next = spans.IsEmpty ? state.Horizon : state.Horizon
                        .RemoveRange(covered.Map(static row => row.Start))
                        .AddOrUpdateRange(spans.AsEnumerable().Where((row, index) => index is 0 || row.Owners != spans[index - 1].Owners))
                        .TryAdd(high, At(high));
                    return (next, state.Pairs + blockers.Map(owner => (A: owner, B: current)));
                });
            return (order, pairs.Strict());
        }

        public Seq<PointF> Solve(Seq<ObjectPlacement> placements) {
            Lazy<Seq<Seq<int>>> layers = new(() => {
                ObjectQuery moved = new(rows.Flatten().Strict());
                return WireGraph.Of(new Connectivity((moved | (moved.Related(Relationship.Inputs) & moved.Related(Relationship.Outputs))).Find(document))).Layers()
                    .Map(layer => layer.Choose(_places.Value.Find).Distinct().Strict()).Filter(static layer => !layer.IsEmpty).Strict();
            });
            Func<SnapTo, Seq<PointF>> snapped = memoUnsafe((SnapTo grid) => boxes.Map(box => grid.Snapped(box.Pivot)).Strict());
            Lazy<(Seq<int> Order, Seq<(int A, int B)> Pairs)> initialVertical = new(() => Horizon(Orientation.Vertical, boxes, static (_, _) => true));
            Seq<float> x = Solved(Orientation.Horizontal, placements, boxes, layers, snapped, initialVertical);
            Seq<(PointF Pivot, RectangleF Bounds)> placedX = boxes.Map((box, at) => (
                Pivot: new PointF(x[at], box.Pivot.Y),
                Bounds: box.Bounds + new PointF(x[at] - box.Pivot.X, 0f))).Strict();
            Lazy<(Seq<int> Order, Seq<(int A, int B)> Pairs)> vertical = new(() => Horizon(Orientation.Vertical, placedX, static (_, _) => true));
            Seq<float> rawY = Solved(Orientation.Vertical, placements, placedX, layers, snapped, vertical);
            bool tidy = placements.Exists(static placement => placement is Tidy);
            ILookup<int, int> above = tidy
                ? vertical.Value.Pairs.ToLookup(static pair => pair.B, static pair => pair.A)
                : Enumerable.Empty<int>().ToLookup(static at => at);
            HashMap<int, float> nudged = tidy
                ? vertical.Value.Order.Fold(HashMap<int, float>(), (held, at) => {
                    float floor = above[at].Aggregate(float.NegativeInfinity, (highest, prior) =>
                        float.Max(highest, boxes[prior].Bounds.Top + (held.Find(prior).IfNone(rawY[prior]) - boxes[prior].Pivot.Y) + boxes[prior].Bounds.Height));
                    float current = rawY[at];
                    float top = boxes[at].Bounds.Top + (current - boxes[at].Pivot.Y);
                    float shifted = current + (floor - top);
                    float scale = float.Max(float.Max(float.Abs(floor), float.Abs(boxes[at].Bounds.Top)), float.Max(float.Abs(shifted), float.Abs(boxes[at].Pivot.Y)));
                    float next = float.IsNegativeInfinity(floor) || top >= floor ? current
                        : boxes[at].Bounds.Top + (shifted - boxes[at].Pivot.Y) >= floor ? shifted
                        : shifted + 2f * (float.BitIncrement(scale) - scale);
                    return next == current ? held : held.Add(at, next);
                })
                : HashMap<int, float>();
            Seq<float> y = nudged.IsEmpty ? rawY : rawY.Map((value, at) => nudged.Find(at).IfNone(value)).Strict();
            return x.Zip(y, static (left, top) => new PointF(left, top));
        }

        private Option<(Option<int> At, IParameterAttributes Ends)> End(Guid id)
            => from parameter in Optional(document.Objects.FindParameter(id))
               from ends in Optional(parameter.Attributes as IParameterAttributes)
               select (_places.Value.Find(Connectivity.GetConnectiveId(parameter)), ends);

        private Seq<float> Solved(
            Orientation axis,
            Seq<ObjectPlacement> placements,
            Seq<(PointF Pivot, RectangleF Bounds)> placed,
            Lazy<Seq<Seq<int>>> layers,
            Func<SnapTo, Seq<PointF>> snapped,
            Lazy<(Seq<int> Order, Seq<(int A, int B)> Pairs)> vertical) {
            Seq<Variable> pivots = boxes.Map(static _ => new Variable()).Strict();
            float Coordinate(int at) => axis.Coordinate(boxes[at].Pivot);
            float Edge(int at, float fraction) => axis.Edge(boxes[at].Bounds, fraction);
            Expression Side(int at, float fraction) => pivots[at] + (Edge(at, fraction) - Coordinate(at));
            Expression Between(int a, int b) => Side(b, 0f) - Side(a, 1f);
            Constraint Kept(int at, double strength) => Constraint.Equal(pivots[at], Coordinate(at), strength);
            Seq<int> Ordered() => toSeq(_indices.OrderBy(at => Edge(at, 0f)));
            Seq<Constraint> Spaced(Seq<int> ordered, Option<int> gap)
                => gap.Match(
                    Some: size => ordered.Zip(ordered.Tail, (a, b) => Constraint.Equal(Between(a, b), size, Strength.Strong)),
                    None: () => ordered.Count switch {
                        > 2 => toSeq(ordered.Window(3, triple => Constraint.Equal(Between(triple[0], triple[1]), Between(triple[1], triple[2]), Strength.Strong)))
                            + Seq(Kept(ordered[0], Strength.Strong), Kept(ordered[^1], Strength.Strong)),
                        _ => [],
                    });

            Expression Endpoint(Option<int> at, float coordinate)
                => at.Map(index => pivots[index] + ((double)coordinate - Coordinate(index))).IfNone(coordinate);

            bool level = placements.Exists(static item => item is Level);
            bool tidyWires = settings.AlignWires && placements.Exists(static item => item is Tidy);
            Seq<Constraint> levels = axis is Orientation.Vertical && (level || tidyWires)
                ? toSeq(document.Objects.AllWires).Choose(wire =>
                    from source in End(wire.Source).Filter(static end => end.Ends.HasOutlet)
                    from target in End(wire.Target).Filter(static end => end.Ends.HasInlet)
                    where source.At != target.At
                    let start = source.Ends.Outlet.Y
                    let end = target.Ends.Inlet.Y
                    where level || float.Abs(start - end) <= settings.WireRadius
                    select Constraint.Equal(Endpoint(source.At, start), Endpoint(target.At, end), Strength.Medium)).Strict()
                : [];
            Seq<Constraint> AlignedTogether(Align alignment) {
                float fraction = alignment.Edge;
                float position = alignment.Coordinate.IfNone(() => Alignment(alignment, boxes));
                return _indices.Map(at => Constraint.Equal(Side(at, fraction), position, Strength.Strong));
            }

            Lazy<Seq<Constraint>> tidy = new(Tidied);
            Seq<Constraint> Tidied() {
                Seq<(int A, int B)> horizontal = Horizon(Orientation.Horizontal, placed, SeparatesHorizontally).Pairs;
                Seq<(int A, int B)> adjacent = axis is Orientation.Horizontal ? horizontal : vertical.Value.Pairs;
                Seq<(int A, int B)> cross = axis is Orientation.Horizontal ? vertical.Value.Pairs : horizontal;
                Seq<float> edges = Sides.Filter(edge => axis.Aligning(edge).Exists(rule => settings.Rules.HasFlag(rule))).Strict();
                return adjacent.Map(pair => Constraint.LessEqual(Side(pair.A, 1f), Side(pair.B, 0f), Strength.Required))
                    + (axis.SpacesGaps(settings) ? adjacent.Map(pair => Constraint.Equal(Between(pair.A, pair.B), axis.Gap(settings), Strength.Strong)) : [])
                    + cross.Choose(pair => edges
                        .Map(fraction => (Fraction: fraction, Delta: float.Abs(Edge(pair.A, fraction) - Edge(pair.B, fraction))))
                        .Filter(near => near.Delta <= settings.EdgeRadius).OrderBy(static near => near.Delta)
                        .Select(near => Some(Constraint.Equal(Side(pair.A, near.Fraction), Side(pair.B, near.Fraction), Strength.Strong))).FirstOrDefault());
            }

            Seq<Constraint> constraints = (placements.Bind(placement => placement switch {
                Align align when align.Axis == axis => AlignedTogether(align),
                Distribute even when even.Axis == axis => Spaced(Ordered(), None),
                Stack stack when stack.Axis == axis => Spaced(Ordered(), stack.Gap.IfNone(axis.Gap(settings))),
                Align or Distribute or Stack => [],
                Level => [],
                Tidy => tidy.Value,
                Layered when axis is Orientation.Horizontal => layers.Value.Zip(layers.Value.Tail, static (a, b) => (A: a, B: b, Boundary: new Variable()))
                    .Bind(row => row.A.Map(a => Constraint.LessEqual(Side(a, 1f), row.Boundary, Strength.Strong))
                        + row.B.Map(b => Constraint.GreaterEqual(Side(b, 0f) - row.Boundary, axis.Gap(settings), Strength.Strong)))
                    + layers.Value.Bind(layer => layer.Zip(layer.Tail, (a, b) => Constraint.Equal(Side(a, 0f), Side(b, 0f), Strength.Strong))),
                Layered => layers.Value.Bind(layer => Spaced(layer, Some(axis.Gap(settings)))),
                Within frame => _indices.Bind(at => Seq(
                    Constraint.GreaterEqual(Side(at, 0f), axis.Edge(frame.Bounds, 0f), Strength.Strong),
                    Constraint.LessEqual(Side(at, 1f), axis.Edge(frame.Bounds, 1f), Strength.Strong))),
                SnapTo grid => snapped(grid).Map((point, at) => Constraint.Equal(pivots[at], axis.Coordinate(point), Strength.Strong)),
            }) + levels).Distinct().Strict();
            Seq<(Variable Head, Variable Term)> links = constraints.Bind(static constraint => toSeq(constraint.Expression.Terms)
                .Map(term => (constraint.Expression.Terms[0].Variable, term.Variable))).Strict();
            ForestDisjointSet<Variable> components = new(pivots.Count);
            links.Map(static link => link.Term).Distinct().Iter(components.MakeSet);
            links.Iter(link => components.Union(link.Head, link.Term));
            HashSet<Variable> fixedComponents = toHashSet(levels.Filter(static row => row.Expression.Terms.Count is 1)
                .Map(row => components.FindSet(row.Expression.Terms[0].Variable)));
            ILookup<Variable, Constraint> groups = constraints.ToLookup(constraint => components.FindSet(constraint.Expression.Terms[0].Variable));
            void Settled(IGrouping<Variable, int> component) {
                Option<int> anchor = Conversions.Present(!fixedComponents.Contains(component.Key), component.MinBy(at => (Coordinate(at), at)));
                double weak = Strength.Weak / component.Count();
                Solver solver = new();
                (toSeq(groups[component.Key]) + toSeq(component).Map(at => Kept(at, anchor == Some(at) ? Strength.Medium : weak))).Iter(solver.AddConstraint);
                solver.Solve();
            }

            toSeq(_indices.Filter(at => components.Contains(pivots[at])).GroupBy(at => components.FindSet(pivots[at]))).Iter(Settled);
            return pivots.Map((pivot, at) => components.Contains(pivot) ? (float)pivot.Value : Coordinate(at)).Strict();
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LayoutAxes {
    internal static Seq<Orientation> All { get; } = toSeq(Enum.GetValues<Orientation>()).Strict();

    extension(Orientation axis) {
        public Orientation Across => axis is Orientation.Horizontal ? Orientation.Vertical : Orientation.Horizontal;

        public string Adverb => axis is Orientation.Horizontal ? "horizontally" : "vertically";

        public float Coordinate(PointF point) => axis is Orientation.Horizontal ? point.X : point.Y;

        public PointF WithCoordinate(PointF point, float coordinate)
            => axis is Orientation.Horizontal ? new(coordinate, point.Y) : new(point.X, coordinate);

        public float Extent(SizeF size) => axis is Orientation.Horizontal ? size.Width : size.Height;

        public SizeF Offset(float distance) => axis is Orientation.Horizontal ? new(distance, 0f) : new(0f, distance);

        public SizeF Along(SizeF offset) => axis.Offset(axis.Extent(offset));

        public float Span(RectangleF box) => axis.Extent(box.Size);

        public float Edge(RectangleF box, float fraction)
            => float.FusedMultiplyAdd(axis.Span(box), fraction, axis.Coordinate(box.Location));

        public PointF Landed(PointF pivot, RectangleF bounds, float fraction, double coordinate)
            => axis.WithCoordinate(pivot, float.CreateSaturating(axis.Coordinate(pivot) + (coordinate - axis.Edge(bounds, fraction))));

        public RectangleF Spanning(RectangleF box, float low, float high)
            => axis is Orientation.Horizontal ? RectangleF.FromSides(low, box.Top, high, box.Bottom) : RectangleF.FromSides(box.Left, low, box.Right, high);

        public float Delta(SnappingAction action) => axis is Orientation.Horizontal ? action.ΔX : action.ΔY;

        public (bool Low, bool High) Sides(ResizingFrame frame)
            => axis is Orientation.Horizontal ? (frame.ResizeLeftEdge, frame.ResizeRightEdge) : (frame.ResizeTopEdge, frame.ResizeBottomEdge);

        public SnappingRule Spacing => axis is Orientation.Horizontal ? SnappingRule.SpaceHorizontalGaps : SnappingRule.SpaceVerticalGaps;

        public Option<SnappingRule> Aligning(float edge)
            => (axis, edge) switch {
                (Orientation.Horizontal, <= 0f) => SnappingRule.AlignLeftEdges,
                (Orientation.Horizontal, 0.5f) => SnappingRule.AlignMiddles,
                (Orientation.Horizontal, >= 1f) => SnappingRule.AlignRightEdges,
                (Orientation.Vertical, <= 0f) => SnappingRule.AlignTopEdges,
                (Orientation.Vertical, >= 1f) => SnappingRule.AlignBottomEdges,
                _ => None,
            };

        public int Gap(SnappingSettings settings)
            => axis is Orientation.Horizontal ? settings.HorizontalGapSize : settings.VerticalGapSize;

        public bool SpacesGaps(SnappingSettings settings)
            => axis is Orientation.Horizontal ? settings.SpaceHorizontalGaps : settings.SpaceVerticalGaps;

        public Nomen Alignment(float edge, string verb) {
            (string first, string middle, string last) = axis is Orientation.Horizontal ? ("left", "center", "right") : ("top", "middle", "bottom");
            string side = edge switch {
                <= 0f => first,
                >= 1f => last,
                0.5f => middle,
                _ => string.Create(CultureInfo.InvariantCulture, $"{edge:P0}"),
            };
            return new($"{verb} {CultureInfo.InvariantCulture.TextInfo.ToTitleCase(side)}", $"{verb} the selected objects to {side}.");
        }
    }
}
