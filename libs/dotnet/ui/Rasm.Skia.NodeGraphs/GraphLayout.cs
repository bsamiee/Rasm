using System.Globalization;
using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using GraphShape.Algorithms.Layout;
using Microsoft.Msagl.Core;
using Microsoft.Msagl.Core.Geometry;
using Microsoft.Msagl.Core.Geometry.Curves;
using Microsoft.Msagl.Core.Layout;
using Microsoft.Msagl.Core.Routing;
using Microsoft.Msagl.Layout.Layered;
using Microsoft.Msagl.Layout.MDS;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class GraphLayoutKind {
    public static readonly GraphLayoutKind Layered = new();
    public static readonly GraphLayoutKind Tree = new();
    public static readonly GraphLayoutKind Circular = new();
    public static readonly GraphLayoutKind Force = new();
    public static readonly GraphLayoutKind Compound = new();
}

public sealed record GraphLayoutOptions {
    public static GraphLayoutOptions Default { get; } = new();

    public GraphLayoutKind Kind { get; init; } = GraphLayoutKind.Layered;
    public Option<LayoutDirection> Direction { get; init; }
    public Option<float> LayerGap { get; init; }
    public Option<float> SliceGap { get; init; }
    public int CrossingRestarts { get; init; }
    public bool RemoveOverlaps { get; init; } = true;
    public RouteMode Routing { get; init; } = RouteMode.Cubic;
    public Option<Interpolation> Curve { get; init; }
    public Option<float> Clearance { get; init; }
    public Option<float> HitWidth { get; init; }

    public LayoutDirection EffectiveDirection(PhysicalAxis flow)
        => Direction.IfNone(() => flow.Map(horizontal: LayoutDirection.LeftToRight, vertical: LayoutDirection.TopToBottom));

    internal bool Reverses(PhysicalAxis flow)
        => (EffectiveDirection(flow), flow == PhysicalAxis.Horizontal) is (LayoutDirection.RightToLeft, true) or (LayoutDirection.BottomToTop, false);

    internal (float Clearance, float HitWidth) WireSize(Vector2 cell) {
        Vector2 safe = GraphNode.SafeCell(cell);
        float extent = float.Min(safe.X, safe.Y);
        return (Clearance.Filter(static value => value is > 0f and < float.PositiveInfinity).IfNone(float.Max(0.1f, extent * 0.35f)),
            HitWidth.Filter(static value => value is > 0f and < float.PositiveInfinity).IfNone(float.Max(0.1f, extent * 0.25f)));
    }
}

public sealed record PlacedGraphNode(GraphNode Node, SKRect Box, Seq<PortAnchor> Ports, bool HiddenByCollapsedGroup);

public sealed record PlacedFrame(NodeFrame Frame, SKRect Box, bool Collapsed, Seq<Key> Members) {
    public Seq<PortAnchor> Ports { get; init; } = [];
}

public closed record GraphLayoutState(SolvedGraphLayout Layout) {
    public sealed record Ready(SolvedGraphLayout Layout) : GraphLayoutState(Layout);

    public sealed record Solving(SolvedGraphLayout Layout) : GraphLayoutState(Layout);

    public sealed record Failed(SolvedGraphLayout Layout, Error Error) : GraphLayoutState(Layout);
}

public sealed class SolvedGraphLayout {
    private readonly SolvedGeometry _geometry;

    internal Graph Snapshot { get; }

    public HashMap<Key, PlacedGraphNode> Nodes { get; }
    public Seq<PlacedGraphNode> OrderedNodes { get; }
    internal Seq<PlacedGraphNode> Shown { get; }
    public HashMap<Socket, PortAnchor> Ports { get; }
    public Seq<PlacedFrame> Frames { get; }

    internal SolvedGraphLayout(Graph snapshot, SolvedGeometry geometry) {
        Snapshot = snapshot;
        _geometry = geometry;
        Ports = toHashMap(SolvedGeometry.Anchored(snapshot, geometry.PortPlacements).Map(static anchor => (anchor.Socket, anchor)));
        OrderedNodes = snapshot.Nodes.Map(node => new PlacedGraphNode(
            node, geometry.NodeBoxes.Find(node.Key).IfNone(SKRect.Empty),
            node.Slots.Choose(slot => Ports.Find(new Socket(node.Key, slot.Port.Key))).Strict(),
            geometry.HiddenNodes.ContainsKey(node.Key))).Strict();
        Nodes = OrderedNodes.Fold(HashMap<Key, PlacedGraphNode>(), static (map, placed) => map.TryAdd(placed.Node.Key, placed));
        Shown = OrderedNodes.Filter(static placed => !placed.HiddenByCollapsedGroup).Strict();
        Frames = snapshot.Frames.Choose(frame => geometry.FrameBoxes.Find(frame.Key).Map(placed =>
            new PlacedFrame(frame, placed.Box, frame.Collapsed, placed.Members) {
                Ports = placed.ExposedPorts.Choose(Ports.Find).Strict(),
            })).Strict();
    }

    public HashMap<Key, Vector2> Positions => _geometry.Positions;
    public HashMap<Key, RoutedWire> Wires => _geometry.Wires;
    public SpatialIndex<Key> NodeIndex => _geometry.NodeIndex;
    public SpatialIndex<Socket> PortIndex => _geometry.PortIndex;
    public SpatialIndex<RoutedWire.Routed> WireIndex => _geometry.WireIndex;
    public SpatialIndex<ObstacleBox> ObstacleIndex => _geometry.Router.Obstacles;
    public Option<SKRect> Bounds => _geometry.Bounds;
    public Seq<(Key First, Key Second)> PinConflicts => _geometry.PinConflicts;

    public Seq<PlacedGraphNode> VisibleNodes(SKRect viewport)
        => NodeIndex.Query(viewport).Choose(Nodes.Find).Strict();

    public Seq<RoutedWire> VisibleWires(SKRect viewport)
        => WireIndex.Query(viewport).Map<RoutedWire>(static wire => wire) +
            toSeq(NodeIndex.Query(viewport).AsEnumerable().Concat(Frames.Filter(frame => frame.Collapsed && frame.Box.IntersectsWithInclusive(viewport))
                    .Map(static frame => frame.Frame.Key)).SelectMany(key => _geometry.Unrouted[key]).DistinctBy(static wire => wire.WireId))
                .Map<RoutedWire>(static wire => wire);

    public Option<Key> HitNode(Vector2 world, float slop = 0f, Option<SKRect> clip = default)
        => Probe(world, slop, clip).Bind(box => NodeIndex.QueryEntries(box).Rev()
            .Find(entry => SKRect.Inflate(entry.Bounds, slop, slop).Contains(SKRect.Create(world, SKSize.Empty))).Map(static entry => entry.Item));

    public Option<Socket> HitPort(Vector2 world, float radius, Option<SKRect> clip = default)
        => Probe(world, radius, clip).Bind(_ => PortIndex.Nearest(world, radius));

    public Option<RoutedWire.Routed> HitWire(Vector2 world, float slop = 0f, Option<SKRect> clip = default)
        => Probe(world, slop, clip).Bind(box => toSeq(from wire in WireIndex.Query(box).Rev()
                                                      let distance = wire.DistanceTo(world)
                                                      where distance <= wire.HitRadius + slop
                                                      orderby distance
                                                      select wire).Head);

    private static Option<SKRect> Probe(Vector2 world, float radius, Option<SKRect> clip)
        => Figure.Placeable(world) && radius is >= 0f and < float.PositiveInfinity && clip.ForAll(rect => rect.Contains(world))
            ? SKRect.Inflate(SKRect.Create(world, SKSize.Empty), radius, radius) : None;

    public RoutedWire Route(Wire wire, Option<Vector2> pointer = default, CancellationToken cancellationToken = default)
        => _geometry.Router.Route([wire], pointer, cancellationToken)[wire.Identity];

    // --- [ARRANGING]

    public HashMap<Key, Vector2> Aligned(Seq<Key> nodes, PhysicalAxis axis, Fraction at) {
        Seq<(Key Key, SKRect Box)> targets = Targets(nodes);
        return GraphBounds.Enclosing(targets.Map(static target => target.Box)).Map(common => toHashMap(targets.Map(target => (target.Key,
            axis.With(target.Box.Location, axis.Of(common.Location) + (float)at * (axis.Of(common.Size) - axis.Of(target.Box.Size))))))).IfNone([]);
    }

    public HashMap<Key, Vector2> Distributed(Seq<Key> nodes, PhysicalAxis axis) {
        Seq<(Key Key, SKRect Box)> targets = toSeq(Targets(nodes).OrderBy(target => axis.Of(target.Box.Location))).Strict();
        if (targets.Count <= 2)
            return toHashMap(targets.Map(static target => (target.Key, (Vector2)target.Box.Location)));

        float start = axis.Of(targets[0].Box.Location);
        float gap = (axis.End(targets[^1].Box) - start - targets.Sum(target => axis.Of(target.Box.Size))) / (targets.Count - 1);
        return toHashMap(targets.Zip(targets.Scan(start, (cursor, target) => cursor + axis.Of(target.Box.Size) + gap),
            (target, at) => (target.Key, axis.With(target.Box.Location, at))));
    }

    public HashMap<Key, Vector2> Separated(Vector2 gap, HashSet<Key> held = default, CancellationToken cancellationToken = default)
        => GraphBounds.Separate(OrderedNodes.Map(placed => (placed.Node.Key, placed.Box, held.Contains(placed.Node.Key), Option<PhysicalAxis>.None)), gap, cancellationToken);

    private Seq<(Key Key, SKRect Box)> Targets(Seq<Key> nodes) => nodes.Choose(key => Nodes.Find(key).Map(placed => (key, placed.Box))).Strict();
}

internal sealed record SolvedGeometry(
    HashMap<Key, Vector2> Positions,
    HashMap<Key, SKRect> NodeBoxes,
    HashMap<Key, Key> HiddenNodes,
    HashMap<Key, (SKRect Box, Seq<Key> Members, Seq<Socket> ExposedPorts)> FrameBoxes,
    Seq<PortPlacement> PortPlacements,
    HashMap<Key, RoutedWire> Wires,
    SpatialIndex<Key> NodeIndex,
    SpatialIndex<Socket> PortIndex,
    SpatialIndex<RoutedWire.Routed> WireIndex,
    WireRouter Router,
    ILookup<Key, RoutedWire.NoRoute> Unrouted,
    Option<SKRect> Bounds,
    Seq<(Key First, Key Second)> PinConflicts) {
    internal static Seq<PortAnchor> Anchored(Graph graph, Seq<PortPlacement> placements)
        => placements.Choose(placed => graph.FindSocket(placed.Socket).Map(found =>
            new PortAnchor(placed.Socket, found.Port, found.Direction, placed.Anchor, placed.Tangent, placed.Unit) { CollapsedFrame = placed.Frame })).Strict();
}

internal sealed record PortPlacement(Socket Socket, Vector2 Anchor, Vector2 Tangent, Vector2 Unit, Option<Key> Frame);

public sealed class LayoutRequest {
    internal sealed record GeometryKey(
        Seq<(Key Key, Vector2 Size, bool Collapsed, Option<int> Rank, bool Pinned, Seq<(Key Key, bool Output, Option<PortSide> Side)> Ports)> Nodes,
        Seq<(Key Identity, Socket From, Socket To, Seq<Vector2> Relays, Option<RouteMode> Routing, float HitWidth, float Clearance)> Wires,
        Seq<(Key Key, bool Collapsed, Seq<Key> Members, Option<SKRect> ExplicitBounds)> Frames,
        Vector2 Cell,
        PhysicalAxis Flow,
        Vector2 Orientation,
        HashMap<Key, Vector2> Pins,
        GraphLayoutOptions Options);

    private static readonly ICache<GeometryKey, SolvedGeometry> s_cache =
        new ConcurrentLruBuilder<GeometryKey, SolvedGeometry>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    public Graph Graph { get; }
    internal GeometryKey Key { get; }
    private Vector2 Cell { get; }
    private PhysicalAxis Flow { get; }
    private Vector2 Orientation { get; }
    private GraphLayoutOptions Options { get; }
    private HashMap<Key, Vector2> Pins { get; }
    private HashMap<Key, Vector2> Sizes { get; }

    public LayoutRequest(
        Graph graph, Vector2 cell, PlotPlane plane, PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> positions = default, Option<GraphLayoutOptions> options = default) {
        Graph = graph;
        Cell = GraphNode.SafeCell(cell);
        Flow = flow;
        Orientation = new Vector2(
            plane.Dimension(PhysicalAxis.Horizontal).Exists(static axis => axis.Domain.Span > 0f) ? 1f : -1f,
            plane.Dimension(PhysicalAxis.Vertical).Exists(static axis => axis.Domain.Span > 0f) ? -1f : 1f);
        Options = options.IfNone(GraphLayoutOptions.Default);
        Pins = positions.IfNone([]).Filter(Figure.Placeable);
        Sizes = graph.Nodes.Fold(HashMap<Key, Vector2>(), (map, node) => map.TryAdd(node.Key, node.Measure(Cell, flow)));
        Key = new GeometryKey(
            graph.Nodes.Map(node => (node.Key, Sizes.Find(node.Key).IfNone(Cell), node.Collapsed, node.Rank, node.Pinned,
                node.Slots.Map(static slot => (slot.Port.Key, slot.Output, slot.Port.Side)).Strict())).Strict(),
            graph.Wires.Map(static wire => (wire.Identity, wire.From, wire.To, wire.Relays.Strict(), wire.Routing, wire.HitWidth, wire.Clearance)).Strict(),
            graph.Frames.Map(static frame => (frame.Key, frame.Collapsed, frame.Nodes, frame.Bounds.Map(static bounds => bounds.Standardized))).Strict(),
            Cell, flow, Orientation, Pins, Options);
    }

    public Option<SolvedGraphLayout> Cached => Known.Map(geometry => new SolvedGraphLayout(Graph, geometry));

    internal Option<SolvedGeometry> Known => s_cache.TryGet(Key, out SolvedGeometry? hit) ? Optional(hit) : None;

    public SolvedGraphLayout Solve(CancellationToken cancellationToken = default) => new(Graph, Geometry(cancellationToken));

    internal SolvedGeometry Geometry(CancellationToken token) {
        token.ThrowIfCancellationRequested();
        return Known.IfNone(() => token.CanBeCanceled ? ComputeUncached() : s_cache.GetOrAdd(Key, _ => ComputeGeometry(token)));

        SolvedGeometry ComputeUncached() {
            SolvedGeometry built = ComputeGeometry(token);
            token.ThrowIfCancellationRequested();
            s_cache.AddOrUpdate(Key, built);
            return built;
        }
    }

    private SolvedGeometry ComputeGeometry(CancellationToken cancellationToken) {
        cancellationToken.ThrowIfCancellationRequested();
        HashMap<Key, Vector2> positions = Positions(cancellationToken);
        HashMap<Key, SKRect> boxes = Sizes.Map((key, size) => SKRect.Create(positions.Find(key).IfNone(Vector2.Zero), new SKSize(size)));

        Seq<(Key First, Key Second)> pinConflicts = GraphBounds.Overlaps(toHashMap(Graph.Nodes
            .Filter(node => node.Pinned || Pins.ContainsKey(node.Key))
            .Choose(node => boxes.Find(node.Key).Map(box => (node.Key, box)))));

        Seq<(Key Key, SKRect Box, bool Collapsed, Seq<Key> Members)> frames = Graph.Frames.Choose(frame => frame.Framed(boxes, Cell.Y).Map(raw => {
            float width = float.Clamp(raw.Width, Cell.X, Cell.X * 1.5f);
            SKRect box = frame.Collapsed
                ? SKRect.Create(Orientation.X >= 0f ? raw.Left : raw.Right - width, Orientation.Y >= 0f ? raw.Top : raw.Bottom - Cell.Y, width, Cell.Y)
                : raw;
            return (frame.Key, box, frame.Collapsed, frame.Nodes);
        })).Strict();
        HashMap<Key, Key> hidden = frames.Filter(static frame => frame.Collapsed)
            .Bind(static frame => frame.Members.Map(member => (Member: member, Frame: frame.Key)))
            .Fold(HashMap<Key, Key>(), static (map, pair) => map.TryAdd(pair.Member, pair.Frame));
        Seq<(SKRect Bounds, Key Key)> visible = Graph.Nodes.Filter(node => !hidden.ContainsKey(node.Key))
            .Choose(node => boxes.Find(node.Key).Map(box => (box, node.Key))).Strict();
        bool Within(Wire wire, Key frame) => hidden.Find(wire.From.Node) == Some(frame) && hidden.Find(wire.To.Node) == Some(frame);

        ILookup<Key, (Socket Socket, Vector2 Normal, Option<int> Row)> exposed = (
            from node in Graph.Nodes
            from frame in hidden.Find(node.Key).ToSeq()
            from slot in node.Slots
            let socket = new Socket(node.Key, slot.Port.Key)
            let attached = Graph.ConnectedTo(socket)
            where attached.IsEmpty || attached.Exists(wire => !Within(wire, frame))
            select (Frame: frame, Port: (socket, Normal(slot.Port, slot.Output), Option<int>.None)))
            .ToLookup(static item => item.Frame, static item => item.Port);

        Seq<(Key Key, SKRect Box, Seq<Key> Members, Seq<PortPlacement> Ports)> placedFrames = frames.Map(frame => (
            frame.Key, frame.Box, frame.Members, frame.Collapsed ? Perimeter(frame.Box, 1, Some(frame.Key), toSeq(exposed[frame.Key])) : [])).Strict();
        Seq<PortPlacement> visiblePorts =
            from node in Graph.Nodes
            where !hidden.ContainsKey(node.Key)
            from box in boxes.Find(node.Key).ToSeq()
            from port in Perimeter(box, node.Rows(Flow), None, node.Slots.Map(slot => (
                new Socket(node.Key, slot.Port.Key), Normal(slot.Port, slot.Output), slot.Port.Side.IsNone ? Some(slot.Index) : None)))
            select port;
        Seq<PortPlacement> placements = toSeq((visiblePorts + placedFrames.Bind(static frame => frame.Ports)).AsEnumerable()
            .DistinctBy(static port => port.Socket)).Strict();
        WireRouter router = new(SolvedGeometry.Anchored(Graph, placements), visible.Map(static item => new ObstacleBox(item.Key, item.Bounds))
            + frames.Filter(static frame => frame.Collapsed).Map(static frame => new ObstacleBox(frame.Key, frame.Box)), Options, Cell);
        Seq<Wire> active = Graph.Wires.Filter(wire => !hidden.Find(wire.From.Node).Exists(frame => Within(wire, frame))).Strict();
        HashMap<Key, RoutedWire> wires = router.Route(active, token: cancellationToken);
        Seq<RoutedWire> orderedWires = active.Map(static wire => wire.Identity).Distinct().Choose(wires.Find).Strict();
        Seq<RoutedWire.Routed> routed = toSeq(orderedWires.OfType<RoutedWire.Routed>()).Strict();
        return new SolvedGeometry(positions, boxes, hidden,
            placedFrames.Fold(HashMap<Key, (SKRect Box, Seq<Key> Members, Seq<Socket> ExposedPorts)>(),
                static (map, frame) => map.TryAdd(frame.Key, (frame.Box, frame.Members, frame.Ports.Map(static port => port.Socket).Strict()))),
            placements, wires, SpatialIndex.Of(visible),
            SpatialIndex.Of(placements.Map(static port => (SKRect.Create(port.Anchor, SKSize.Empty), port.Socket))),
            SpatialIndex.Of(routed.Map(static wire => (SKRect.Inflate(wire.Bounds, wire.HitRadius, wire.HitRadius), wire))),
            router,
            (from wire in orderedWires.OfType<RoutedWire.NoRoute>()
             from owner in Seq(wire.From.Node, wire.To.Node).Map(node => hidden.Find(node).IfNone(node)).Distinct()
             select (owner, wire)).ToLookup(static item => item.owner, static item => item.wire),
            GraphBounds.Enclosing(visible.Map(static item => item.Bounds) + frames.Map(static frame => frame.Box) + routed.Map(static wire => wire.Bounds)),
            pinConflicts);

        Vector2 Normal(Port port, bool output)
            => port.Side.Map(static side => side.Outward).IfNone(() => Flow.With(Vector2.Zero, output == Options.Reverses(Flow) ? -1f : 1f));

        Seq<PortPlacement> Perimeter(
            SKRect box, int rows, Option<Key> frame, Seq<(Socket Socket, Vector2 Normal, Option<int> Row)> ports)
            => toSeq(ports.GroupBy(static slot => slot.Normal)).Bind(side => {
                Seq<(Socket Socket, Vector2 Normal, Option<int> Row)> slots = toSeq(side).Strict();
                bool labeled = rows > 1 && side.Key.X is not 0f && slots.ForAll(static slot => slot.Row.IsSome);
                return slots.Map((slot, index) => {
                    float fraction = labeled ? (slot.Row.IfNone(index) + 1.5f) / rows : (index + 0.5f) / slots.Count;
                    Vector2 unit = Vector2.Lerp(new Vector2(fraction), (side.Key + Vector2.One) * 0.5f, Vector2.Abs(side.Key));
                    Vector2 at = Vector2.Lerp(box.Location, new Vector2(box.Right, box.Bottom), (unit - new Vector2(0.5f)) * Orientation + new Vector2(0.5f));
                    return new PortPlacement(slot.Socket, at, side.Key * Orientation, unit, frame);
                });
            }).Strict();
    }

    public HashMap<Key, Vector2> Positions(CancellationToken cancellationToken = default) {
        cancellationToken.ThrowIfCancellationRequested();
        if (Graph.Nodes.ForAll(node => Pins.ContainsKey(node.Key)))
            return Pins;

        LayoutDirection direction = Options.EffectiveDirection(Flow);
        PhysicalAxis axis = direction is LayoutDirection.LeftToRight or LayoutDirection.RightToLeft ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;
        float heading = direction is LayoutDirection.RightToLeft or LayoutDirection.BottomToTop ? -1f : 1f;
        float layerGap = Options.LayerGap.Filter(static gap => gap is >= 0f and < float.PositiveInfinity).IfNone(axis.Of(Cell));
        float sliceGap = Options.SliceGap.Filter(static gap => gap is >= 0f and < float.PositiveInfinity).IfNone(axis.Cross.Of(Cell));
        double scale = Math.ScaleB(1d, 10 - Math.ILogB(float.Min(Cell.X, Cell.Y)));
        bool layered = Options.Kind == GraphLayoutKind.Layered;
        IBidirectionalGraph<Key, SEquatableEdge<Key>> topology = Graph.Topology;
        HashMap<Key, Vector2> pins = toHashMap(toSeq(Sizes.Keys).Choose(key => Pins.Find(key).Map(at => (key, Mirrored(key, at)))));
        HashMap<Key, int> ranks = Graph.Nodes.Choose(static node => node.Rank.Map(rank => (node.Key, Rank: rank)))
            .Fold(HashMap<Key, int>(), static (map, item) => map.TryAdd(item.Key, item.Rank));

        (Seq<Seq<Key>> coupled, Seq<Seq<Key>> free) = (Options.Kind == GraphLayoutKind.Circular || Options.Kind == GraphLayoutKind.Compound
            ? [toSeq(topology.Vertices).Strict()] : Graph.Islands).Partition(island => island.Exists(ranks.ContainsKey));
        Seq<Key> constrained = coupled.Flatten().Strict();
        HashMap<Key, long> layers = layered && !constrained.IsEmpty ? Layers() : ranks.Map(static rank => (long)rank);
        HashMap<long, float> bands = toSeq(layers.AsIterable().GroupBy(static pair => pair.Value, pair => axis.Of(SizeOf(pair.Key))).OrderBy(static row => row.Key))
            .Fold((Bands: HashMap<long, float>(), Next: 0L, End: 0f), (state, row) => {
                float extent = row.Max();
                float start = state.End + (state.Bands.IsEmpty ? 0L : row.Key - state.Next) * (axis.Of(Cell) + layerGap);
                return (state.Bands.Add(row.Key, start + extent * 0.5f), row.Key + 1L, start + extent + layerGap);
            }).Bands;

        Seq<Seq<Key>> islands = constrained.IsEmpty ? free : [constrained, .. free];
        (Seq<HashMap<Key, Vector2>> anchored, Seq<HashMap<Key, Vector2>> loose) = islands.Map(Arranged).Strict().Partition(block => block.Keys.Exists(pins.ContainsKey));
        HashMap<Key, Vector2> raw = Packed(loose, anchored.Fold(pins, static (map, block) => map.TryAddRange(block.AsIterable())));

        bool spaced = (layered || Options.Kind == GraphLayoutKind.Force) && pins.IsEmpty && ranks.IsEmpty;
        HashMap<Key, Vector2> placed = (Options.RemoveOverlaps && !spaced
            ? GraphBounds.Separate(Graph.Nodes.Choose(node => raw.Find(node.Key).Map(at => (
                node.Key, SKRect.Create(at, new SKSize(SizeOf(node.Key))), node.Pinned || pins.ContainsKey(node.Key),
                layers.ContainsKey(node.Key) ? Some(axis.Cross) : None))).Strict(), axis.With(new Vector2(sliceGap), layerGap), cancellationToken)
            : raw).Map(Mirrored);
        Vector2 origin = pins.IsEmpty ? (Vector2)Extent(placed).Location : Vector2.Zero;
        return placed.Map(at => at - origin).AddOrUpdateRange(Pins.AsIterable());

        Vector2 SizeOf(Key key) => Sizes.Find(key).IfNone(Cell);

        Vector2 Mirrored(Key key, Vector2 corner) {
            Vector2 half = SizeOf(key) * 0.5f;
            return (corner + half) * Orientation - half;
        }

        SKRect Extent(HashMap<Key, Vector2> nodes)
            => GraphBounds.Enclosing(toSeq(nodes.AsIterable()).Map(pair => SKRect.Create(pair.Value, new SKSize(SizeOf(pair.Key))))).IfNone(SKRect.Empty);

        HashMap<Key, long> Layers() {
            Seq<(int Rank, Key Key)> rails = toSeq(constrained.Choose(key => ranks.Find(key).Map(rank => (Rank: rank, Key: key)))
                .AsEnumerable().DistinctBy(static rail => rail.Rank).OrderBy(static rail => rail.Rank)).Strict();
            HashMap<int, Key> heads = toHashMap(rails);
            Key HeadOf(Key key) => ranks.Find(key).Bind(heads.Find).IfNone(key);

            BidirectionalGraph<Key, SEquatableTaggedEdge<Key, long>> order = new(allowParallelEdges: false);
            _ = order.AddVertexRange(constrained.Map(HeadOf));
            _ = order.AddEdgeRange(rails.Zip(rails.Tail).Map(static pair =>
                new SEquatableTaggedEdge<Key, long>(pair.First.Key, pair.Second.Key, (long)pair.Second.Rank - pair.First.Rank)));
            foreach (SEquatableEdge<Key> edge in constrained.Bind(key => toSeq(topology.OutEdges(key)))) {
                (Key from, Key to) = (HeadOf(edge.Source), HeadOf(edge.Target));
                if (from != to)
                    _ = order.AddEdge(order.ShortestPath(to, from, cancellationToken: cancellationToken).IsSome ? new(to, from, 1L) : new(from, to, 1L));
            }

            HashMap<Key, long> earliest = toSeq(order.TopologicalSort()).Fold(HashMap<Key, long>(), (known, key) => known.Add(key,
                order.InEdges(key).Aggregate(0L, (latest, edge) => long.Max(latest, known.Find(edge.Source).IfNone(0L) + edge.Tag))));
            return toHashMap(constrained.Map(key => {
                Key head = HeadOf(key);
                return (key, order.IsInEdgesEmpty(head) && !order.IsOutEdgesEmpty(head)
                    ? order.OutEdges(head).Min(edge => earliest.Find(edge.Target).IfNone(0L) - edge.Tag)
                    : earliest.Find(head).IfNone(0L));
            }));
        }

        HashMap<Key, Vector2> Arranged(Seq<Key> island) {
            HashMap<Key, Vector2> solved = island.Count is 1 ? HashMap((island[0], Vector2.Zero))
                : Options.Kind.Switch(island, layered: Layered, tree: Tree, circular: Circular, force: Force, compound: Compound);
            HashMap<Key, Vector2> rows = toHashMap(island.Choose(key =>
                from at in solved.Find(key)
                from layer in layers.Find(key)
                from center in bands.Find(layer)
                select (key, axis.With(at, heading * center - axis.Of(SizeOf(key)) * 0.5f))));
            Vector2 shift = Between(rows, solved);
            HashMap<Key, Vector2> snapped = solved.Map((key, at) => rows.Find(key).Map(row => row + shift).IfNone(at));
            Vector2 offset = Between(snapped, pins);
            return snapped.Map(at => at + offset);

            Vector2 Between(HashMap<Key, Vector2> current, HashMap<Key, Vector2> desired) {
                Seq<Vector2> moves = island.Choose(key => from at in current.Find(key) from target in desired.Find(key) select target - at).Strict();
                return moves.Fold(Vector2.Zero, static (sum, move) => sum + move) / int.Max(1, moves.Count);
            }
        }

        HashMap<Key, Vector2> Packed(Seq<HashMap<Key, Vector2>> blocks, HashMap<Key, Vector2> around) {
            if (blocks.IsEmpty)
                return around;

            SKRect taken = Extent(around);
            Vector2 start = around.IsEmpty ? Vector2.Zero : axis.With(taken.Location, axis.End(taken) + layerGap);
            Seq<RectangleToPack<(HashMap<Key, Vector2> Nodes, Vector2 Corner)>> pieces = blocks.Map(block => {
                SKRect box = Extent(block);
                Vector2 room = new Vector2(box.Width, box.Height) + axis.With(new Vector2(sliceGap), layerGap);
                return new RectangleToPack<(HashMap<Key, Vector2> Nodes, Vector2 Corner)>(new Rectangle(0d, 0d, room.X, room.Y), (block, box.Location));
            }).Strict();
            new OptimalRectanglePacking<(HashMap<Key, Vector2> Nodes, Vector2 Corner)>(pieces, PackingConstants.GoldenRatio).Complete(cancellationToken);
            return pieces.Fold(around, (placed, piece) => {
                Vector2 offset = start + new Vector2((float)piece.Rectangle.Left, (float)piece.Rectangle.Bottom) - piece.Data.Corner;
                return placed.TryAddRange(piece.Data.Nodes.Map(at => at + offset).AsIterable());
            });
        }

        HashMap<Key, Vector2> Layered(Seq<Key> nodes)
            => Solved(nodes, axis.Cross, (graph, drawn) => {
                SugiyamaLayoutSettings settings = new() {
                    NodeSeparation = sliceGap * scale - 0.5d,
                    LayerSeparation = layerGap * scale,
                    MinNodeWidth = 0d,
                    MinNodeHeight = 0d,
                    RepetitionCoefficientForOrdering = 1 + int.Max(0, Options.CrossingRestarts),
                    EdgeRoutingSettings = { EdgeRoutingMode = EdgeRoutingMode.None },
                };
                Seq<Seq<Key>> rows = toSeq(nodes.Filter(layers.ContainsKey).GroupBy(key => layers[key]).OrderBy(static row => row.Key).Select(static row => toSeq(row).Strict())).Strict();
                rows.Filter(static row => row.Count > 1).Iter(row => settings.PinNodesToSameLayer([.. row.Map(key => drawn[key])]));
                rows.Zip(rows.Tail).Iter(pair => settings.AddUpDownConstraint(drawn[pair.First[0]], drawn[pair.Second[0]]));
                return new LayeredLayout(graph, settings);
            });

        HashMap<Key, Vector2> Force(Seq<Key> nodes) {
            double reach = (layerGap + Math.Sqrt(nodes.Sum(key => (double)SizeOf(key).X * SizeOf(key).Y) / nodes.Count)) * scale;
            return Solved(nodes, axis, (graph, _) => new MdsGraphLayout(new MdsLayoutSettings {
                NodeSeparation = sliceGap * scale,
                RemoveOverlaps = Options.RemoveOverlaps,
                RunInParallel = false,
                ScaleX = reach,
                ScaleY = reach,
            }, graph));
        }

        HashMap<Key, Vector2> Solved(Seq<Key> nodes, PhysicalAxis across, Func<GeometryGraph, HashMap<Key, Node>, AlgorithmBase> build) {
            HashMap<Key, Node> drawn = toHashMap(nodes.Map(key => (key, new Node(CurveFactory.CreateRectangle(
                across.Of(SizeOf(key)) * scale, across.Cross.Of(SizeOf(key)) * scale, default)))));
            GeometryGraph graph = new();
            nodes.Iter(key => graph.Nodes.Add(drawn[key]));
            foreach (SEquatableEdge<Key> edge in nodes.Bind(key => toSeq(topology.OutEdges(key))).Filter(static edge => edge.Source != edge.Target)) {
                int step = layered ? (from tail in layers.Find(edge.Source) from head in layers.Find(edge.Target) select head.CompareTo(tail)).IfNone(1) : 1;
                if (step is not 0)
                    graph.Edges.Add(step > 0 ? new Edge(drawn[edge.Source], drawn[edge.Target]) : new Edge(drawn[edge.Target], drawn[edge.Source]));
            }

            build(graph, drawn).Complete(cancellationToken);
            int listed = graph.Nodes.GroupBy(static node => node.Center.Y).Sum(static row => Ascents([.. row.Select(static node => node.Center.X)]));
            return drawn.Map((key, node) => across.With(new Vector2((float)(-heading * node.Center.Y / scale)),
                (float)(node.Center.X / (listed < 0 ? -scale : scale))) - SizeOf(key) * 0.5f);

            static int Ascents(double[] centers) => centers.Select((at, index) => centers.Skip(index + 1).Sum(later => Math.Sign(later - at))).Sum();
        }

        HashMap<Key, Vector2> Tree(Seq<Key> nodes)
            => Centered(nodes, (graph, sizes) => new SimpleTreeLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>(
                graph, sizes, new SimpleTreeLayoutParameters {
                    Direction = direction,
                    LayerGap = layerGap,
                    VertexGap = sliceGap,
                    SpanningTreeGeneration = SpanningTreeGeneration.BFS,
                }) { Rand = new Random(0) });

        HashMap<Key, Vector2> Circular(Seq<Key> nodes)
            => Centered(nodes, static (graph, sizes) => new CircularLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>(
                graph, sizes, new CircularLayoutParameters()) { Rand = new Random(0) });

        HashMap<Key, Vector2> Centered(Seq<Key> nodes, Func<BidirectionalGraph<Key, SEquatableEdge<Key>>, System.Collections.Generic.Dictionary<Key, GraphShape.Size>,
            ILayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>> build) {
            ILayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>> algorithm = build(
                nodes.ToBidirectionalGraph(key => topology.OutEdges(key).Where(static edge => edge.Source != edge.Target), allowParallelEdges: false),
                nodes.ToDictionary(static key => key, key => new GraphShape.Size(SizeOf(key).X, SizeOf(key).Y)));
            cancellationToken.ThrowIfCancellationRequested();
            using CancellationTokenRegistration registration = cancellationToken.Register(algorithm.Abort);
            algorithm.Started += (_, _) => {
                if (cancellationToken.IsCancellationRequested)
                    algorithm.Abort();
            };
            algorithm.Compute();
            cancellationToken.ThrowIfCancellationRequested();
            return toHashMap(nodes.Map(key => {
                Vector2 center = algorithm.VerticesPositions.TryGetValue(key, out GraphShape.Point point) ? new Vector2((float)point.X, (float)point.Y) : Vector2.Zero;
                return (key, (Figure.Placeable(center) ? center : Vector2.Zero) - SizeOf(key) * 0.5f);
            }));
        }

        HashMap<Key, Vector2> Compound(Seq<Key> nodes) {
            const float PackageCell = 32f;
            float unit = PackageCell / float.Min(Cell.X, Cell.Y);
            HashMap<Key, string> names = toHashMap(nodes.Map(static (key, index) => (key, index.ToString(CultureInfo.InvariantCulture))));
            HashMap<Key, int> owners = Graph.Frames.Map(static (frame, index) => (frame.Nodes, Index: index))
                .Bind(static frame => frame.Nodes.Map(member => (Member: member, frame.Index)))
                .Fold(HashMap<Key, int>(), static (map, pair) => map.TryAdd(pair.Member, pair.Index));
            Sugiyama.LayoutResult result = Sugiyama.HierarchicalLayout.Compute(new(
                axis.Map(horizontal: heading > 0f ? Sugiyama.LayoutDirection.LR : Sugiyama.LayoutDirection.RL,
                    vertical: heading > 0f ? Sugiyama.LayoutDirection.TD : Sugiyama.LayoutDirection.BT),
                [.. nodes.Map(key => new Sugiyama.LayoutNode(names[key], SizeOf(key).X * unit, SizeOf(key).Y * unit))],
                [.. nodes.Bind(key => toSeq(topology.OutEdges(key))).Filter(static edge => edge.Source != edge.Target)
                    .Map(edge => new Sugiyama.LayoutEdge(names[edge.Source], names[edge.Target]))],
                [.. nodes.Choose(key => owners.Find(key).Map(owner => (Owner: owner, Name: names[key]))).GroupBy(static item => item.Owner, static item => item.Name)
                    .Select(static frame => new Sugiyama.LayoutSubgraph(frame.Key.ToString(CultureInfo.InvariantCulture), "", [.. frame], []))]),
                new() {
                    Padding = 0d,
                    NodeSpacing = sliceGap * unit,
                    LayerSpacing = layerGap * unit,
                    ComponentSpacing = sliceGap * unit,
                    SeparateComponents = false,
                    BalancedPlacement = true,
                    UseModelOrderForRealNodes = true,
                    CrossingRestarts = int.Max(0, Options.CrossingRestarts),
                    GroupPadding = Cell.Y * unit,
                    GroupHeaderHeight = 0d,
                    CancellationToken = cancellationToken,
                });
            return toHashMap(toSeq(result.Nodes).Map(node => (
                nodes[int.Parse(node.Id, CultureInfo.InvariantCulture)], new Vector2((float)(node.X / unit), (float)(node.Y / unit)))));
        }
    }
}

public sealed class GraphLayoutSession : IDisposable {
    private readonly Lock _gate = new();
    private readonly StateSource<long> _finished = StateSource.Held(0L);
    private Option<GraphLayoutState> _state;
    private Option<LayoutRequest> _latest;
    private Option<CancellationTokenSource> _work;
    private Task _worker = Task.CompletedTask;
    private bool _disposed;

    public StateReading<Option<GraphLayoutState>> State => new(IO.lift(() => { lock (_gate) return _state; }), _finished.Changed);

    public SolvedGraphLayout Resolve(LayoutRequest request) {
        lock (_gate) {
            ObjectDisposedException.ThrowIf(_disposed, this);
            bool repeated = _latest.Exists(latest => latest.Key == request.Key);
            _latest = request;
            return _state.Filter(_ => request.Known.IsNone).Match(
                Some: state => repeated && state is GraphLayoutState.Solving or GraphLayoutState.Failed ? state.Layout : Started(state.Layout),
                None: Settled);
        }

        SolvedGraphLayout Started(SolvedGraphLayout shown) {
            _work.Iter(static work => work.Cancel());
            CancellationTokenSource source = new();
            (_work, _state) = (source, new GraphLayoutState.Solving(shown));
            _worker = SolveAsync(_worker, request, source);
            return shown;
        }

        SolvedGraphLayout Settled() {
            _work.Iter(static work => work.Cancel());
            SolvedGraphLayout solved = request.Solve();
            (_work, _state) = (None, new GraphLayoutState.Ready(solved));
            return solved;
        }
    }

    private async Task SolveAsync(Task earlier, LayoutRequest request, CancellationTokenSource source) {
        await earlier.ConfigureAwait(false);
        Fin<SolvedGeometry> outcome = await Task.Run(() => Try.lift(() => request.Geometry(source.Token)).Run(), CancellationToken.None).ConfigureAwait(false);
        bool wanted;
        lock (_gate) {
            wanted = _work.Exists(work => ReferenceEquals(work, source));
            if (wanted) {
                _work = None;
                _state = _state.Map(state => outcome.Bind(geometry => Try.lift(() => new SolvedGraphLayout(_latest.IfNone(request).Graph, geometry)).Run())
                    .Match<GraphLayoutState>(Succ: static layout => new GraphLayoutState.Ready(layout), Fail: error => new GraphLayoutState.Failed(state.Layout, error)));
            }

            source.Dispose();
        }

        if (wanted)
            _ = _finished.Write(new Commit<long>(nameof(State), static count => count + 1L)).RunSafe();
    }

    public void Dispose() {
        lock (_gate) {
            _disposed = true;
            _work.Iter(static work => work.Cancel());
            _work = None;
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LayoutAlgorithms {
    extension(AlgorithmBase algorithm) {
        internal void Complete(CancellationToken token) {
            token.ThrowIfCancellationRequested();
            CancelToken cancel = new();
            using CancellationTokenRegistration registration = token.Register(() => cancel.Canceled = true);
            algorithm.Run(cancel);
        }
    }
}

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
