using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using SkiaSharp;

namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Where a port is, and the way a wire leaves it")]
public sealed record PlacedPort(PortKey Key, Port Port, Vector2 At, Vector2 Outward) {
    public bool Receives { get; init; }
    public bool Emits { get; init; }

    [Description("The node it is on, or the collapsed frame in place of it")]
    public Key Owner { get; init; } = Key.Node;
}

[Description("Box and ports of a node or a frame. A frame has ports while it is collapsed, those of its nodes that wires outside can reach")]
public sealed record Placed<T>(T Value, SKRect Box, Seq<PlacedPort> Ports) where T : notnull;

[Description("A graph with a place for every node and a way for every wire, all in units of the plane")]
public sealed class PlacedGraph {
    private readonly HashMap<Key, Placed<GraphNode>> _nodes;
    private readonly HashMap<PortKey, PlacedPort> _ports;
    private readonly HashMap<Key, Placed<NodeFrame>> _frames;
    private readonly SpatialIndex<Key> _nodeIndex;
    private readonly SpatialIndex<PortKey> _portIndex;
    private readonly SpatialIndex<Key> _wireIndex;
    private readonly WireRouter _router;

    public Graph Graph { get; }

    [Description("Corner of every node, those inside a collapsed frame too")]
    public HashMap<Key, Vector2> Positions { get; }

    [Description("Nodes in sight, in the order of the graph")]
    public Seq<Placed<GraphNode>> Nodes { get; }

    public Seq<Placed<NodeFrame>> Frames { get; }

    [Description("Ways of the wires in sight, or why one could not be drawn")]
    public HashMap<Key, Fin<WireRoute>> Wires { get; }

    public Option<SKRect> Bounds { get; }

    [Description("Nodes a person placed over one another")]
    public Seq<(Key First, Key Second)> Overlaps { get; }

    internal PlacedGraph(Graph graph, GraphLayout layout, Vector2 facing, CancellationToken token) {
        Graph = graph;
        HashMap<Key, Vector2> sizes = graph.Nodes.Fold(HashMap<Key, Vector2>(), (map, node) => map.TryAdd(node.Key, node.Measured(layout, graph.Collapsed.Contains(node.Key))));
        Positions = new NodePlacement(graph, layout, sizes, token).Positions(facing);
        HashMap<Key, SKRect> boxes = sizes.Map((key, size) => SKRect.Create(Positions.Find(key).IfNone(Vector2.Zero), new SKSize(size)));
        Overlaps = GraphBounds.Overlaps(boxes.Filter((key, _) => graph.Placed.ContainsKey(key)));

        Seq<(NodeFrame Frame, SKRect Box, bool Collapsed)> frames = graph.Frames.Choose(frame => (frame.Bounds.Map(static stated => stated.Standardized)
            || GraphBounds.Enclosing(frame.Nodes.Choose(boxes.Find), layout.Cell.Y)).Map(whole => {
                float width = float.Clamp(whole.Width, layout.Cell.X, layout.Cell.X * 1.5f);
                bool collapsed = graph.Collapsed.Contains(frame.Key);
                return (frame, collapsed ? SKRect.Create(facing.X >= 0f ? whole.Left : whole.Right - width, facing.Y >= 0f ? whole.Top : whole.Bottom - layout.Cell.Y, width, layout.Cell.Y)
                    : whole, collapsed);
            })).Strict();
        HashMap<Key, Key> hiding = frames.Filter(static frame => frame.Collapsed).Bind(static frame => frame.Frame.Nodes.Map(node => (Node: node, Frame: frame.Frame.Key)))
            .Fold(HashMap<Key, Key>(), static (map, pair) => map.TryAdd(pair.Node, pair.Frame));
        bool Within(Wire wire, Key frame) => hiding.Find(wire.From.Node) == Some(frame) && hiding.Find(wire.To.Node) == Some(frame);

        Nodes = toSeq(graph.Nodes.Filter(node => !hiding.ContainsKey(node.Key)).AsEnumerable().DistinctBy(static node => node.Key))
            .Map(node => new Placed<GraphNode>(node, boxes[node.Key], Perimeter(boxes[node.Key], node.Key, graph.Collapsed.Contains(node.Key) ? 1 : node.Rows(layout.Flow), node.Slots))).Strict();
        Frames = frames.Map(frame => new Placed<NodeFrame>(frame.Frame, frame.Box, !frame.Collapsed ? [] : Perimeter(frame.Box, frame.Frame.Key, 1,
            frame.Frame.Nodes.Filter(node => hiding.Find(node) == Some(frame.Frame.Key)).Choose(graph.FindNode).Bind(static node => node.Slots)
                .Filter(slot => graph.ConnectedTo(slot.Key) is var attached && (attached.IsEmpty || attached.Exists(wire => !Within(wire, frame.Frame.Key))))))).Strict();
        Seq<PlacedPort> ports = (Nodes.Bind(static node => node.Ports) + Frames.Bind(static frame => frame.Ports)).Strict();
        Seq<(Key Owner, SKRect Bounds)> obstacles = (Nodes.Map(static node => (Owner: node.Value.Key, Bounds: node.Box))
            + frames.Filter(static frame => frame.Collapsed).Map(static frame => (Owner: frame.Frame.Key, Bounds: frame.Box))).Strict();
        Seq<Wire> wires = graph.Wires.Filter(wire => !hiding.Find(wire.From.Node).Exists(frame => Within(wire, frame))).Strict();

        _router = new(ports, obstacles, layout);
        Wires = _router.Route(wires, token: token);
        _nodes = toHashMap(Nodes.Map(static node => (node.Value.Key, node)));
        _frames = Frames.Fold(HashMap<Key, Placed<NodeFrame>>(), static (map, frame) => map.TryAdd(frame.Value.Key, frame));
        _ports = ports.Fold(HashMap<PortKey, PlacedPort>(), static (map, port) => map.TryAdd(port.Key, port));
        _nodeIndex = SpatialIndex.Of(Nodes.Map(static node => (node.Box, node.Value.Key)));
        _portIndex = SpatialIndex.Of(ports.Map(static port => (SKRect.Create(port.At, SKSize.Empty), port.Key)));
        _wireIndex = SpatialIndex.Of(wires.Map(static wire => wire.Identity).Distinct().Choose(key => Wires.Find(key).Bind(static route => route.ToOption())
            .Map(route => (SKRect.Inflate(route.Bounds, route.HitWidth * 0.5f, route.HitWidth * 0.5f), key))));
        Bounds = GraphBounds.Enclosing(obstacles.Map(static box => box.Bounds) + Frames.Map(static frame => frame.Box)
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

    [Description("A node in sight. One inside a collapsed frame is not")]
    public Option<Placed<GraphNode>> FindNode(Key key) => _nodes.Find(key);

    public Option<PlacedPort> FindPort(PortKey key) => _ports.Find(key);

    public Option<Placed<NodeFrame>> FindFrame(Key key) => _frames.Find(key);

    public Seq<Key> NodesIn(SKRect region) => _nodeIndex.Query(region);

    [Description("Wires that reach into a region, and those of its nodes that could not be drawn")]
    public Seq<Key> WiresIn(SKRect region) {
        Seq<PlacedPort> ports = NodesIn(region).Choose(_nodes.Find).Bind(static node => node.Ports)
            + Frames.Filter(frame => frame.Box.IntersectsWithInclusive(region)).Bind(static frame => frame.Ports);
        return (_wireIndex.Query(region) + ports.Bind(port => Graph.ConnectedTo(port.Key)).Map(static wire => wire.Identity)
            .Filter(key => Wires.Find(key).Exists(static route => route.IsFail))).Distinct().Strict();
    }

    public Option<Key> HitNode(Vector2 at, float slop = 0f)
        => Probe(at, slop).Bind(box => _nodeIndex.QueryEntries(box).Rev()
            .Find(entry => SKRect.Inflate(entry.Bounds, slop, slop).Contains(SKRect.Create(at, SKSize.Empty))).Map(static entry => entry.Item));

    public Option<PortKey> HitPort(Vector2 at, float radius) => Probe(at, radius).Bind(_ => _portIndex.Nearest(at, radius));

    public Option<Key> HitWire(Vector2 at, float slop = 0f)
        => Probe(at, slop).Bind(box => toSeq(from key in _wireIndex.Query(box).Rev()
                                             from route in Wires[key].ToSeq()
                                             let distance = route.DistanceTo(at)
                                             where distance <= route.HitWidth * 0.5f + slop
                                             orderby distance
                                             select key).Head);

    [Description("The way of a wire the graph may not hold yet. Given a pointer, it ends there")]
    public Fin<WireRoute> Route(Wire wire, Option<Vector2> pointer = default, CancellationToken token = default)
        => _router.Route([wire], pointer, token)[wire.Identity];

    private static Option<SKRect> Probe(Vector2 at, float radius)
        => Figure.Placeable(at) && radius is >= 0f and < float.PositiveInfinity ? SKRect.Inflate(SKRect.Create(at, SKSize.Empty), radius, radius) : None;

    // --- [ARRANGING]

    [Description("Places for nodes with one edge, or their middles, on a line")]
    public HashMap<Key, Vector2> Aligned(Seq<Key> nodes, PhysicalAxis axis, Fraction at) {
        Seq<Placed<GraphNode>> targets = nodes.Choose(_nodes.Find).Strict();
        return GraphBounds.Enclosing(targets.Map(static target => target.Box)).Map(common => toHashMap(targets.Map(target => (target.Value.Key,
            axis.With(target.Box.Location, axis.Of(common.Location) + (float)at * (axis.Of(common.Size) - axis.Of(target.Box.Size))))))).IfNone([]);
    }

    [Description("Places for nodes with equal gaps between the first and the last")]
    public HashMap<Key, Vector2> Distributed(Seq<Key> nodes, PhysicalAxis axis) {
        Seq<Placed<GraphNode>> targets = toSeq(nodes.Choose(_nodes.Find).OrderBy(target => axis.Of(target.Box.Location))).Strict();
        if (targets.Count <= 2)
            return toHashMap(targets.Map(static target => (target.Value.Key, (Vector2)target.Box.Location)));

        float start = axis.Of(targets[0].Box.Location);
        float gap = (axis.End(targets[^1].Box) - start - targets.Sum(target => axis.Of(target.Box.Size))) / (targets.Count - 1);
        return toHashMap(targets.Zip(targets.Scan(start, (cursor, target) => cursor + axis.Of(target.Box.Size) + gap),
            (target, at) => (target.Value.Key, axis.With(target.Box.Location, at))));
    }

    [Description("Places for all nodes with a gap between any two, the nearest there are. Held ones stay")]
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
        float across = gap.X is > 0f and < float.PositiveInfinity ? gap.X : 0f;
        float down = gap.Y is > 0f and < float.PositiveInfinity ? gap.Y : 0f;
        return toSeq(boxes.OrderBy(static item => item.Fixed ? 0 : item.Travel.IsSome ? 1 : 2))
            .Fold((Positions: HashMap<Key, Vector2>(), Walls: Seq<SKRect>()), (state, item) => {
                token.ThrowIfCancellationRequested();
                SKRect box = item.Box.Standardized;
                Vector2 corner = item.Fixed ? (Vector2)box.Location : Closest(box, state.Walls, item.Travel);
                SKRect settled = SKRect.Create(corner, box.Size);
                float reach = float.Max(float.Max(float.Abs(settled.Left), float.Abs(settled.Right)), float.Max(float.Abs(settled.Top), float.Abs(settled.Bottom)));
                float rounding = 4f * (float.BitIncrement(reach) - reach);
                return (state.Positions.TryAdd(item.Key, corner), state.Walls.Add(SKRect.Inflate(settled, across - rounding, down - rounding)));
            }).Positions;

        Vector2 Closest(SKRect box, Seq<SKRect> walls, Option<PhysicalAxis> travel) {
            if (!walls.Exists(box.IntersectsWith))
                return box.Location;

            Seq<SKRect> forbidden = walls.Map(wall => new SKRect(Before(wall.Left, box.Width), Before(wall.Top, box.Height), wall.Right, wall.Bottom)).Strict();
            PhysicalAxis axis = travel.IfNone(PhysicalAxis.Vertical);
            PhysicalAxis cross = axis.Cross;
            float offset = cross.Of(box.Location);
            float desired = axis.Of(box.Location);
            Seq<SKRect> starts = toSeq(forbidden.OrderBy(wall => axis.Of(wall.Location))).Strict();
            Seq<SKRect> ends = toSeq(forbidden.OrderByDescending(axis.End)).Strict();
            Seq<float> candidates = travel.IsSome ? Seq(offset) : forbidden.Bind(wall => Seq(cross.Of(wall.Location), cross.End(wall))).Add(offset).Distinct();
            return candidates.Map(Candidate).MinBy(point => {
                double dx = (double)point.X - box.Left;
                double dy = (double)point.Y - box.Top;
                return dx * dx + dy * dy;
            });

            Vector2 Candidate(float at) {
                token.ThrowIfCancellationRequested();
                bool Crosses(SKRect wall) => cross.Of(wall.Location) < at && at < cross.End(wall);
                float after = starts.Filter(Crosses).Fold(desired, (held, wall) =>
                    axis.Of(wall.Location) < held && held < axis.End(wall) ? axis.End(wall) : held);
                float before = ends.Filter(Crosses).Fold(desired, (held, wall) =>
                    axis.Of(wall.Location) < held && held < axis.End(wall) ? axis.Of(wall.Location) : held);
                return axis.With(cross.With(Vector2.Zero, at), (double)desired - before <= (double)after - desired ? before : after);
            }

            static float Before(float edge, float extent) {
                float at = edge - extent;
                return at + extent <= edge ? at : float.BitDecrement(at);
            }
        }
    }
}
