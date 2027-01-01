using System.Numerics;
using NetTopologySuite.Geometries;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlacedPort(PortKey Key, Port Port, Vector2 At, Vector2 Outward) {
    public bool Receives { get; init; }
    public bool Emits { get; init; }

    public Key Owner { get => field ?? Key.Node; init; }
}

public sealed record PlacedBox<T>(T Value, SKRect Box, Seq<PlacedPort> Ports) where T : notnull;

public sealed class PlacedGraph {
    private readonly HashMap<Key, PlacedBox<GraphNode>> _nodes;
    private readonly HashMap<Key, PlacedBox<NodeFrame>> _frames;
    private readonly SpatialIndex<Key> _nodeIndex;
    private readonly SpatialIndex<PortKey> _portIndex;
    private readonly SpatialIndex<Key> _wireIndex;
    private readonly WireRouter _router;

    public Graph Graph { get; }
    public HashMap<Key, Vector2> Positions { get; }
    public Seq<PlacedBox<GraphNode>> Nodes { get; }
    public Seq<PlacedBox<NodeFrame>> Frames { get; }
    public HashMap<Key, Fin<WireRoute>> Wires { get; }
    public Option<SKRect> Bounds { get; }
    public Seq<(Key First, Key Second)> Overlaps { get; }

    internal PlacedGraph(Graph graph, GraphLayout layout, Vector2 facing, Option<HashMap<Key, Vector2>> previous, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        Graph = graph;
        HashMap<Key, Vector2> sizes = toHashMap(graph.Nodes.Map(node => (node.Key, node.Measured(layout, graph.Collapsed.Contains(node.Key)))));
        Positions = new NodePlacement(graph, layout, sizes, token).Positions(facing, previous);
        HashMap<Key, SKRect> boxes = sizes.Map((key, size) => SKRect.Create(Positions.Find(key).IfNone(Vector2.Zero), new SKSize(size)));
        Overlaps = GraphBounds.Overlaps(boxes.Filter((key, _) => graph.Placed.ContainsKey(key)));

        Seq<(NodeFrame Frame, SKRect Box, bool Collapsed)> frames = graph.Frames.Choose(frame => (frame.Bounds.Map(static stated => stated.Standardized)
            || GraphBounds.Enclosing(frame.Nodes.Choose(boxes.Find), layout.Cell.Y)).Map(whole => {
                float width = float.Clamp(whole.Width, layout.Cell.X, layout.Cell.X * 1.5f);
                bool collapsed = graph.Collapsed.Contains(frame.Key);
                return (frame, collapsed ? SKRect.Create(facing.X >= 0f ? whole.Left : whole.Right - width, facing.Y >= 0f ? whole.Top : whole.Bottom - layout.Cell.Y, width, layout.Cell.Y)
                    : whole, collapsed);
            })).Strict();
        HashMap<Key, Key> hiding = toHashMap(frames.Filter(static frame => frame.Collapsed).Bind(static frame => frame.Frame.Nodes.Map(node => (node, frame.Frame.Key))));
        bool Within(Wire wire, Key frame) => hiding.Find(wire.From.Node) == Some(frame) && hiding.Find(wire.To.Node) == Some(frame);

        Nodes = toSeq(graph.Nodes.Filter(node => !hiding.ContainsKey(node.Key)).AsEnumerable().DistinctBy(static node => node.Key))
            .Map(node => new PlacedBox<GraphNode>(node, boxes[node.Key], Perimeter(boxes[node.Key], node.Key, graph.Collapsed.Contains(node.Key) ? 1 : node.Rows(layout.Flow), node.Slots))).Strict();
        Frames = frames.Map(frame => new PlacedBox<NodeFrame>(frame.Frame, frame.Box, !frame.Collapsed ? [] : Perimeter(frame.Box, frame.Frame.Key, 1,
            frame.Frame.Nodes.Filter(node => hiding.Find(node) == Some(frame.Frame.Key)).Choose(graph.FindNode).Bind(static node => node.Slots)
                .Filter(slot => graph.ConnectedTo(slot.Key) is var attached && (attached.IsEmpty || attached.Exists(wire => !Within(wire, frame.Frame.Key))))))).Strict();
        Seq<PlacedPort> ports = (Nodes.Bind(static node => node.Ports) + Frames.Bind(static frame => frame.Ports)).Strict();
        Seq<(Key Owner, SKRect Bounds)> obstacles = (Nodes.Map(static node => (Owner: node.Value.Key, Bounds: node.Box))
            + frames.Filter(static frame => frame.Collapsed).Map(static frame => (Owner: frame.Frame.Key, Bounds: frame.Box))).Strict();
        Seq<Wire> wires = toSeq(graph.Wires.Filter(wire => !hiding.Find(wire.From.Node).Exists(frame => Within(wire, frame))).DistinctBy(static wire => wire.Identity)).Strict();

        _router = new(ports, obstacles, layout, previous.IsSome);
        Wires = _router.Route(wires, token: token);
        _nodes = toHashMap(Nodes.Map(static node => (node.Value.Key, node)));
        _frames = toHashMap(Frames.Map(static frame => (frame.Value.Key, frame)));
        _nodeIndex = SpatialIndex.Of(Nodes.Map(static node => (node.Box, node.Value.Key)));
        _portIndex = SpatialIndex.Of(ports.Map(static port => (SKRect.Create(port.At, SKSize.Empty), port.Key)));
        _wireIndex = SpatialIndex.Of(from wire in wires
                                     let key = wire.Identity
                                     from box in Wires[key].Match(
                                         Succ: static route => Seq(SKRect.Inflate(route.Bounds, route.HitWidth * 0.5f, route.HitWidth * 0.5f)),
                                         Fail: _ => Seq(wire.From, wire.To).Choose(FindPort).Choose(port => FindNode(port.Owner).Map(static node => node.Box) || FindFrame(port.Owner).Map(static frame => frame.Box)))
                                     select (box, key));
        Bounds = GraphBounds.Enclosing(Nodes.Map(static node => node.Box) + Frames.Map(static frame => frame.Box)
            + toSeq(Wires.Values).Choose(static route => route.ToOption()).Map(static route => route.Bounds));

        Seq<PlacedPort> Perimeter(SKRect box, Key owner, int rows, Seq<Slot> slots)
            => toSeq(slots.GroupBy(Normal)).Bind(side => {
                Seq<Slot> held = toSeq(side).Strict();
                (Seq<Slot> spread, Seq<Slot> exact) = held.Partition(slot => Share(slot, side.Key).IsNone);
                bool labeled = rows > 1 && side.Key.X is not 0f && held.ForAll(static slot => slot.Port.Side.IsNone);
                return spread.Map((slot, index) => At(slot, labeled ? (slot.Index + 1.5f) / rows : (index + 0.5f) / spread.Count))
                    + exact.Choose(slot => Share(slot, side.Key).Map(share => At(slot, share)));

                PlacedPort At(Slot slot, float share) {
                    Vector2 unit = Vector2.Lerp(new Vector2(share), (side.Key + Vector2.One) * 0.5f, Vector2.Abs(side.Key));
                    return new(slot.Key, slot.Port, Vector2.Lerp(box.Location, new Vector2(box.Right, box.Bottom), (unit - new Vector2(0.5f)) * facing + new Vector2(0.5f)), side.Key * facing) {
                        Receives = slot.Receives, Emits = slot.Emits, Owner = owner,
                    };
                }
            }).Strict();

        Vector2 Normal(Slot slot)
            => slot.Port.Side.Map(static side => (side.Vector - UnitPoint.Center.Vector) switch {
                var offset when float.Abs(offset.X) >= float.Abs(offset.Y) => new Vector2(float.CopySign(1f, offset.X), 0f),
                var offset => new Vector2(0f, float.CopySign(1f, offset.Y)),
            }).IfNone(() => layout.Flow.With(Vector2.Zero, slot.Output == layout.Reverses ? -1f : 1f));

        static Option<float> Share(Slot slot, Vector2 normal)
            => slot.Port.Side.Map(side => normal.X is 0f ? side.Vector.X : side.Vector.Y).Filter(static share => share is not 0.5f);
    }

    // --- [READS]

    public Option<PlacedBox<GraphNode>> FindNode(Key key) => _nodes.Find(key);
    public Option<PlacedPort> FindPort(PortKey key) => _router.Ports.Find(key);
    public Option<PlacedBox<NodeFrame>> FindFrame(Key key) => _frames.Find(key);

    public Seq<Key> NodesIn(SKRect region) => _nodeIndex.Query(region);

    public Seq<Key> WiresIn(SKRect region) => _wireIndex.Query(region).Distinct();

    public Option<Key> HitNode(Vector2 at, float slop = 0f) => _nodeIndex.Query(Around(at, slop)).Last;
    public Option<PortKey> HitPort(Vector2 at, float radius) => _portIndex.Nearest(at, radius);

    public Option<Key> HitWire(Vector2 at, float slop = 0f)
        => (from key in _wireIndex.Query(Around(at, slop)).Rev()
            from route in Wires[key].ToSeq()
            let distance = route.DistanceTo(at)
            where distance <= route.HitWidth * 0.5f + slop
            select (Key: Some(key), Distance: distance)).DefaultIfEmpty().MinBy(static hit => hit.Distance).Key;

    public Fin<WireRoute> Route(Wire wire, Option<Vector2> pointer = default, CancellationToken token = default)
        => _router.Route([wire], pointer, token)[wire.Identity];

    private static SKRect Around(Vector2 at, float slop) => SKRect.Inflate(SKRect.Create(at, SKSize.Empty), slop, slop);

    // --- [ARRANGING]

    public HashMap<Key, Vector2> Aligned(Seq<Key> nodes, PhysicalAxis axis, Fraction at) {
        Seq<PlacedBox<GraphNode>> targets = nodes.Choose(_nodes.Find).Strict();
        return GraphBounds.Enclosing(targets.Map(static target => target.Box)).Map(common => toHashMap(targets.Map(target => (target.Value.Key,
            axis.With(target.Box.Location, axis.Of(common.Location) + (float)at * (axis.Of(common.Size) - axis.Of(target.Box.Size))))))).IfNone([]);
    }

    public HashMap<Key, Vector2> Distributed(Seq<Key> nodes, PhysicalAxis axis) {
        Seq<PlacedBox<GraphNode>> targets = toSeq(nodes.Choose(_nodes.Find).OrderBy(target => axis.Of(target.Box.Location))).Strict();
        float start = targets.Head.Map(first => axis.Of(first.Box.Location)).IfNone(0f);
        float gap = (targets.Last.Map(last => axis.End(last.Box)).IfNone(0f) - start - targets.Sum(target => axis.Of(target.Box.Size))) / int.Max(1, targets.Count - 1);
        return toHashMap(targets.Offsets(start, (cursor, target) => cursor + axis.Of(target.Box.Size) + gap,
            (target, at) => (target.Value.Key, axis.With(target.Box.Location, at))));
    }

    public HashMap<Key, Vector2> Separated(Vector2 gap, HashSet<Key> held = default, CancellationToken token = default)
        => GraphBounds.Separate(Nodes.Map(node => (node.Value.Key, node.Box, held.Contains(node.Value.Key), Option<PhysicalAxis>.None)), gap, token);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GraphBounds {
    internal static Option<SKRect> Enclosing(Seq<SKRect> boxes, float margin = 0f)
        => boxes.Head.Map(first => SKRect.Inflate(boxes.Tail.Fold(first.Standardized, static (acc, box) => SKRect.Union(acc, box.Standardized)), margin, margin));

    internal static Seq<(Key First, Key Second)> Overlaps(HashMap<Key, SKRect> boxes) {
        Seq<(SKRect Bounds, Key Key)> items = toSeq(boxes.AsIterable().Select(static pair => (pair.Value.Standardized, pair.Key))).Strict();
        SpatialIndex<Key> index = SpatialIndex.Of(items);
        return (from pair in items.Map(static (item, ordinal) => (item.Bounds, item.Key, Ordinal: ordinal))
                from hit in index.QueryEntries(pair.Bounds)
                where hit.Order > pair.Ordinal && pair.Bounds.IntersectsWith(hit.Bounds)
                select (pair.Key, hit.Item)).Strict();
    }

    internal static HashMap<Key, Vector2> Separate(
        Seq<(Key Key, SKRect Box, bool Fixed, Option<PhysicalAxis> Travel)> boxes, Vector2 gap, CancellationToken token) {
        Vector2 room = Figure.Placeable(gap) ? Vector2.Max(gap, Vector2.Zero) : Vector2.Zero;
        NetTopologySuite.Index.Quadtree.Quadtree<(Envelope Region, SKRect Box)> walls = new();
        HashMap<Key, Vector2> positions = [];
        foreach ((Key key, SKRect bounds, bool pinned, Option<PhysicalAxis> travel) in boxes.OrderBy(static item => item.Fixed ? 0 : item.Travel.IsSome ? 1 : 2)) {
            token.ThrowIfCancellationRequested();
            SKRect box = bounds.Standardized;
            Vector2 corner = pinned ? (Vector2)box.Location : Closest(box, travel);
            SKRect settled = SKRect.Create(corner, box.Size);
            SKRect wall = SKRect.Inflate(settled, Margin(room.X, settled.Left, settled.Right), Margin(room.Y, settled.Top, settled.Bottom));
            Envelope region = Region(wall);
            walls.Insert(region, (region, wall));
            positions = positions.TryAdd(key, corner);
        }

        return positions;

        static Envelope Region(SKRect box) => new(box.Left, box.Right, box.Top, box.Bottom);

        static float Margin(float spacing, float from, float to) {
            float reach = float.Max(float.Abs(from), float.Abs(to));
            return float.Max(0f, spacing - 4f * (float.BitIncrement(reach) - reach));
        }

        Vector2 Closest(SKRect box, Option<PhysicalAxis> travel) {
            if (!walls.Query(Region(box)).Any(wall => box.IntersectsWith(wall.Box)))
                return box.Location;

            PhysicalAxis axis = travel.IfNone(PhysicalAxis.Vertical);
            PhysicalAxis cross = axis.Cross;
            float offset = cross.Of(box.Location);
            float desired = axis.Of(box.Location);
            Envelope strip = axis.Map(horizontal: new Envelope(double.NegativeInfinity, double.PositiveInfinity, box.Top, box.Bottom),
                vertical: new Envelope(box.Left, box.Right, double.NegativeInfinity, double.PositiveInfinity));
            Vector2 aligned = Candidate(Forbidden(strip), offset);
            if (travel.IsSome)
                return aligned;

            double reach = double.Abs((double)axis.Of(aligned) - desired);
            Seq<SKRect> nearby = Forbidden(new Envelope(box.Left - reach, box.Right + reach, box.Top - reach, box.Bottom + reach));
            return nearby.Bind(wall => Seq(cross.Of(wall.Location), cross.End(wall))).Distinct()
                .Filter(at => at != offset && double.Abs((double)at - offset) <= reach)
                .Map(at => Candidate(nearby, at)).Add(aligned)
                .MinBy(point => double.Hypot((double)point.X - box.Left, (double)point.Y - box.Top));

            Seq<SKRect> Forbidden(Envelope region) => toSeq(from wall in walls.Query(region)
                                                            where region.Intersects(wall.Region)
                                                            let bounds = new SKRect(Before(wall.Box.Left, box.Width), Before(wall.Box.Top, box.Height), wall.Box.Right, wall.Box.Bottom)
                                                            orderby axis.Of(bounds.Location)
                                                            select bounds).Strict();

            Vector2 Candidate(Seq<SKRect> starts, float at) {
                token.ThrowIfCancellationRequested();
                (float before, float after) = starts.Filter(wall => cross.Of(wall.Location) < at && at < cross.End(wall))
                    .Map(wall => (Low: axis.Of(wall.Location), High: axis.End(wall)))
                    .FoldWhile((Low: float.NegativeInfinity, High: float.NegativeInfinity),
                        static (held, span) => span.Low >= held.High ? span : (held.Low, float.Max(held.High, span.High)),
                        step => step.Value.Low < float.Max(desired, step.State.High));
                float nearest = after <= desired ? desired : (double)desired - before <= (double)after - desired ? before : after;
                return axis.With(cross.With(Vector2.Zero, at), nearest);
            }

            static float Before(float edge, float extent) {
                float at = edge - extent;
                return at + extent <= edge ? at : float.BitDecrement(at);
            }
        }
    }
}
