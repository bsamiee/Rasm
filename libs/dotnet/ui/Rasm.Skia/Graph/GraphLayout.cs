using System.Globalization;
using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using GraphShape;
using GraphShape.Algorithms.Layout;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.Graph;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class GraphLayoutKind {
    public static readonly GraphLayoutKind Layered = new();
    public static readonly GraphLayoutKind Tree = new();
    public static readonly GraphLayoutKind Circular = new();
    public static readonly GraphLayoutKind Force = new();
    public static readonly GraphLayoutKind Compound = new();
}

[SmartEnum]
public sealed partial class AlignEdge {
    public static readonly AlignEdge Leading = new();
    public static readonly AlignEdge Center = new();
    public static readonly AlignEdge Trailing = new();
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
    public HashMap<Key, int> Ranks { get; init; }
    public HashMap<Key, Vector2> Pinned { get; init; }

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

public closed record GraphLayoutState {
    public sealed record Idle : GraphLayoutState;

    public sealed record Ready(SolvedGraphLayout Layout) : GraphLayoutState;

    public sealed record Solving(SolvedGraphLayout Previous) : GraphLayoutState;

    public sealed record Failed(SolvedGraphLayout Previous, Error Error) : GraphLayoutState;
}

public sealed class SolvedGraphLayout {
    private readonly SolvedGeometry _geometry;

    internal SolvedGraphLayout(GraphSnapshot snapshot, SolvedGeometry geometry) {
        Snapshot = snapshot;
        _geometry = geometry;
        Ports = SolvedGeometry.Anchors(snapshot, geometry.PortPlacements);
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

    internal GraphSnapshot Snapshot { get; }
    public long Revision => Snapshot.Revision;
    public HashMap<Key, Vector2> Positions => _geometry.Positions;
    public HashMap<Key, PlacedGraphNode> Nodes { get; }
    public Seq<PlacedGraphNode> OrderedNodes { get; }
    internal Seq<PlacedGraphNode> Shown { get; }
    public HashMap<Socket, PortAnchor> Ports { get; }
    public Seq<PlacedFrame> Frames { get; }
    public HashMap<Key, RoutedWire> Wires => _geometry.Wires;
    public SpatialIndex<Key> NodeIndex => _geometry.NodeIndex;
    public SpatialIndex<Socket> PortIndex => _geometry.PortIndex;
    public SpatialIndex<RoutedWire.Routed> WireIndex => _geometry.WireIndex;
    public SpatialIndex<ObstacleBox> ObstacleIndex => _geometry.ObstacleIndex;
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

    public RoutedWire RoutePreview(
        Key previewId, Socket from, Vector2 pointer, Option<Socket> snapTo, RouteMode mode, float clearance, float hitWidth,
        Option<Interpolation> curve = default, CancellationToken cancellationToken = default)
        => Ports.Find(from).Match(
            Some: start => GraphRouter.RoutePreview(previewId, start, pointer, snapTo.Bind(Ports.Find), ObstacleIndex, mode, clearance, hitWidth, curve, cancellationToken),
            None: () => new RoutedWire.NoRoute(previewId, from, snapTo.IfNone(from), SkiaReason.Missing));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GraphBounds {
    public static Option<SKRect> Enclosing(Seq<SKRect> boxes, float margin = 0f)
        => boxes.Head.Map(first => SKRect.Inflate(boxes.Tail.Fold(first.Standardized, static (acc, box) => SKRect.Union(acc, box.Standardized)), margin, margin));

    public static Seq<(Key First, Key Second)> Overlaps(HashMap<Key, SKRect> boxes) {
        if (boxes.Count <= 1)
            return [];

        Seq<(SKRect Bounds, Key Key)> items = toSeq(boxes.AsIterable().Select(static pair => (pair.Value.Standardized, pair.Key))).Strict();
        SpatialIndex<Key> index = SpatialIndex.Of(items);
        return (from pair in items.Map(static (item, ordinal) => (item.Bounds, item.Key, Ordinal: ordinal))
                from hit in index.QueryEntries(pair.Bounds)
                where hit.Order > pair.Ordinal && pair.Bounds.IntersectsWith(hit.Bounds)
                select (pair.Key, hit.Item)).Strict();
    }

    public static HashMap<Key, Vector2> Aligned(HashMap<Key, SKRect> boxes, Seq<Key> targets, PhysicalAxis axis, AlignEdge edge) {
        Seq<(Key Key, SKRect Box)> items = Targets(boxes, targets);
        float fraction = edge.Map(leading: 0f, center: 0.5f, trailing: 1f);
        return Enclosing(items.Map(static item => item.Box)).Map(common => toHashMap(
            from item in items
            let space = axis.Of(common.Size) - axis.Of(item.Box.Size)
            select (item.Key, axis.With(item.Box.Location, axis.Of(common.Location) + fraction * space)))).IfNone([]);
    }

    public static HashMap<Key, Vector2> Distributed(HashMap<Key, SKRect> boxes, Seq<Key> targets, PhysicalAxis axis) {
        Seq<(Key Key, SKRect Box)> ordered = toSeq(Targets(boxes, targets).OrderBy(item => axis.Of(item.Box.Location))).Strict();
        return ordered.Count <= 2 ? toHashMap(ordered.Map(static item => (item.Key, new Vector2(item.Box.Location.X, item.Box.Location.Y)))) : Placed();

        HashMap<Key, Vector2> Placed() {
            float start = axis.Of(ordered[0].Box.Location);
            float gap = (axis.End(ordered[^1].Box) - start - ordered.Sum(item => axis.Of(item.Box.Size))) / (ordered.Count - 1);
            return toHashMap(ordered.Zip(ordered.Scan(start, (cursor, item) => cursor + axis.Of(item.Box.Size) + gap),
                (item, at) => (item.Key, axis.With(item.Box.Location, at))));
        }
    }

    private static Seq<(Key Key, SKRect Box)> Targets(HashMap<Key, SKRect> boxes, Seq<Key> targets)
        => targets.Choose(key => boxes.Find(key).Map(box => (key, box.Standardized))).Strict();

    public static HashMap<Key, Vector2> RemoveOverlaps(HashMap<Key, SKRect> boxes, float horizontalGap, float verticalGap, HashSet<Key> pinned = default)
        => Separate(toSeq(boxes.AsIterable()).Map(pair => (pair.Key, pair.Value, pinned.Contains(pair.Key), Option<PhysicalAxis>.None)),
            new Vector2(horizontalGap, verticalGap), CancellationToken.None);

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

public static class GraphLayoutSolver {
    public static SolvedGraphLayout Solve(
        GraphSnapshot snapshot, Vector2 cell, PlotPlane plane, PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> explicitPositions, GraphLayoutOptions options, CancellationToken cancellationToken = default)
        => new(snapshot, Request(snapshot, cell, plane, flow, explicitPositions, options).Solve(cancellationToken));

    public static bool TryGetCached(
        GraphSnapshot snapshot, Vector2 cell, PlotPlane plane, PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> explicitPositions, GraphLayoutOptions options, out SolvedGraphLayout? solved) {
        solved = Request(snapshot, cell, plane, flow, explicitPositions, options).Cached
            .Match<SolvedGraphLayout?>(geometry => new SolvedGraphLayout(snapshot, geometry), None: static () => null);
        return solved is not null;
    }

    public static HashMap<Key, Vector2> ComputePositions(
        GraphSnapshot snapshot, Vector2 cell, PlotPlane plane, PhysicalAxis flow, GraphLayoutOptions options, CancellationToken cancellationToken = default)
        => Request(snapshot, cell, plane, flow, None, options).ComputePositions(cancellationToken);

    internal static LayoutRequest Request(
        GraphSnapshot snapshot, Vector2 cell, PlotPlane plane, PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> explicitPositions, GraphLayoutOptions options)
        => new(snapshot, GraphNode.SafeCell(cell), flow, new Vector2(
            plane.Dimension(PhysicalAxis.Horizontal).Exists(static axis => axis.Domain.Span > 0f) ? 1f : -1f,
            plane.Dimension(PhysicalAxis.Vertical).Exists(static axis => axis.Domain.Span > 0f) ? -1f : 1f), explicitPositions, options);
}

// --- [CACHE] ---------------------------------------------------------------------------

internal sealed record SolvedGeometry(
    HashMap<Key, Vector2> Positions,
    HashMap<Key, SKRect> NodeBoxes,
    HashMap<Key, Key> HiddenNodes,
    HashMap<Key, (SKRect Box, Seq<Key> Members, Seq<Socket> ExposedPorts)> FrameBoxes,
    HashMap<Socket, PortPlacement> PortPlacements,
    HashMap<Key, RoutedWire> Wires,
    SpatialIndex<Key> NodeIndex,
    SpatialIndex<Socket> PortIndex,
    SpatialIndex<RoutedWire.Routed> WireIndex,
    SpatialIndex<ObstacleBox> ObstacleIndex,
    ILookup<Key, RoutedWire.NoRoute> Unrouted,
    Option<SKRect> Bounds,
    Seq<(Key First, Key Second)> PinConflicts) {

    internal static HashMap<Socket, PortAnchor> Anchors(GraphSnapshot snapshot, HashMap<Socket, PortPlacement> placements)
        => toHashMap(toSeq(placements.AsIterable()).Choose(pair => snapshot.FindSocket(pair.Key).Map(found => (
            pair.Key, new PortAnchor(pair.Key, found.Port, found.Direction, pair.Value.Anchor, pair.Value.Tangent, pair.Value.Unit) {
                CollapsedFrame = pair.Value.Frame,
            }))));
}

internal sealed record PortPlacement(Vector2 Anchor, Vector2 Tangent, Vector2 Unit, Option<Key> Frame);

internal sealed class LayoutRequest {
    private static readonly ICache<GeometryKey, SolvedGeometry> s_cache =
        new ConcurrentLruBuilder<GeometryKey, SolvedGeometry>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    internal sealed record GeometryKey(
        Seq<(Key Key, Vector2 Size, bool Collapsed, Option<int> Rank, bool Pinned, Seq<(Key Key, bool Output, PortSide Side)> Ports)> Nodes,
        Seq<(Key Identity, Socket From, Socket To, Seq<Vector2> Relays, Option<RouteMode> Routing, float HitWidth, float Clearance)> Wires,
        Seq<(Key Key, bool Collapsed, Seq<Key> Members, Option<SKRect> ExplicitBounds)> Frames,
        Vector2 Cell,
        PhysicalAxis Flow,
        Vector2 Orientation,
        GraphLayoutOptions Options);

    internal LayoutRequest(
        GraphSnapshot snapshot, Vector2 cell, PhysicalAxis flow, Vector2 orientation,
        Option<HashMap<Key, Vector2>> explicitPositions, GraphLayoutOptions options) {
        Snapshot = snapshot;
        Cell = cell;
        Flow = flow;
        Orientation = orientation;
        Options = options with {
            Pinned = options.Pinned.Filter(Figure.Placeable)
                .AddOrUpdateRange(explicitPositions.IfNone([]).Filter(Figure.Placeable).AsIterable()),
        };
        ILookup<Option<Key>, Key> grouped = snapshot.Nodes.ToLookup(static node => node.Group, static node => node.Key);
        Groups = snapshot.Frames.Map(frame => (frame, frame switch {
            NodeFrame.Members members => members.Nodes,
            NodeFrame.Bounds => toSeq(grouped[Some(frame.Key)]),
        })).Strict();
        Sizes = snapshot.Nodes.Fold(HashMap<Key, Vector2>(), (map, node) => map.TryAdd(node.Key, node.Measure(cell, flow)));
        Key = new GeometryKey(
            snapshot.Nodes.Map(node => (node.Key, Sizes.Find(node.Key).IfNone(cell), node.Collapsed, node.Rank, node.Pinned,
                node.Slots.Map(static slot => (slot.Port.Key, slot.Output, slot.Port.Side)).Strict())).Strict(),
            snapshot.Wires.Map(static wire => (wire.Identity, wire.From, wire.To, wire.Relays.Strict(), wire.Routing, wire.HitWidth, wire.Clearance)).Strict(),
            Groups.Map(static group => (group.Frame.Key, group.Frame.Collapsed, group.Members,
                group.Frame is NodeFrame.Bounds bounds ? Some(bounds.Frame.Standardized) : None)).Strict(),
            cell, flow, orientation, Options);
    }

    internal GraphSnapshot Snapshot { get; }
    internal GeometryKey Key { get; }
    private Vector2 Cell { get; }
    private PhysicalAxis Flow { get; }
    private Vector2 Orientation { get; }
    private GraphLayoutOptions Options { get; }
    private Seq<(NodeFrame Frame, Seq<Key> Members)> Groups { get; }
    private HashMap<Key, Vector2> Sizes { get; }

    internal Option<SolvedGeometry> Cached => s_cache.TryGet(Key, out SolvedGeometry? hit) ? Optional(hit) : None;

    internal SolvedGeometry Solve(CancellationToken token) {
        token.ThrowIfCancellationRequested();
        return Cached.IfNone(() => token.CanBeCanceled ? ComputeUncached() : s_cache.GetOrAdd(Key, _ => ComputeGeometry(token)));

        SolvedGeometry ComputeUncached() {
            SolvedGeometry built = ComputeGeometry(token);
            token.ThrowIfCancellationRequested();
            s_cache.AddOrUpdate(Key, built);
            return built;
        }
    }

    private SolvedGeometry ComputeGeometry(CancellationToken cancellationToken) {
        cancellationToken.ThrowIfCancellationRequested();
        HashMap<Key, Vector2> positions = ComputePositions(cancellationToken);
        HashMap<Key, SKRect> boxes = Sizes.Map((key, size) => SKRect.Create(positions.Find(key).IfNone(Vector2.Zero), new SKSize(size)));

        Seq<(Key First, Key Second)> pinConflicts = GraphBounds.Overlaps(toHashMap(Snapshot.Nodes
            .Filter(node => node.Pinned || Options.Pinned.ContainsKey(node.Key))
            .Choose(node => boxes.Find(node.Key).Map(box => (node.Key, box)))));

        Seq<(Key Key, SKRect Box, bool Collapsed, Seq<Key> Members)> frames = Groups.Choose(group => group.Frame.Framed(boxes, Cell.Y).Map(raw => {
            float width = float.Clamp(raw.Width, Cell.X, Cell.X * 1.5f);
            SKRect box = group.Frame.Collapsed
                ? SKRect.Create(Orientation.X >= 0f ? raw.Left : raw.Right - width, Orientation.Y >= 0f ? raw.Top : raw.Bottom - Cell.Y, width, Cell.Y)
                : raw;
            return (group.Frame.Key, box, group.Frame.Collapsed, group.Members);
        })).Strict();
        HashMap<Key, Key> hidden = frames.Filter(static frame => frame.Collapsed)
            .Bind(static frame => frame.Members.Map(member => (Member: member, Frame: frame.Key)))
            .Fold(HashMap<Key, Key>(), static (map, pair) => map.TryAdd(pair.Member, pair.Frame));
        Seq<(SKRect Bounds, Key Key)> visible = Snapshot.Nodes.Filter(node => !hidden.ContainsKey(node.Key))
            .Choose(node => boxes.Find(node.Key).Map(box => (box, node.Key))).Strict();
        bool Within(Wire wire, Key frame) => hidden.Find(wire.From.Node) == Some(frame) && hidden.Find(wire.To.Node) == Some(frame);

        ILookup<Key, (Socket Socket, Vector2 Normal, Option<int> Row)> exposed = (
            from node in Snapshot.Nodes
            from frame in hidden.Find(node.Key).ToSeq()
            from slot in node.Slots
            let socket = new Socket(node.Key, slot.Port.Key)
            let attached = Snapshot.ConnectedTo(socket)
            where attached.IsEmpty || attached.Exists(wire => !Within(wire, frame))
            select (Frame: frame, Port: (socket, Normal(slot.Port, slot.Output), Option<int>.None)))
            .ToLookup(static item => item.Frame, static item => item.Port);

        Seq<(Key Key, SKRect Box, Seq<Key> Members, Seq<(Socket Socket, PortPlacement Placement)> Ports)> placedFrames = frames.Map(frame => (
            frame.Key, frame.Box, frame.Members, frame.Collapsed ? Perimeter(frame.Box, 1, Some(frame.Key), toSeq(exposed[frame.Key])) : [])).Strict();
        Seq<(Socket Socket, PortPlacement Placement)> visiblePorts =
            from node in Snapshot.Nodes
            where !hidden.ContainsKey(node.Key)
            from box in boxes.Find(node.Key).ToSeq()
            from port in Perimeter(box, node.Rows(Flow), None, node.Slots.Map(slot => (
                new Socket(node.Key, slot.Port.Key), Normal(slot.Port, slot.Output), slot.Port.Side == PortSide.Auto ? Some(slot.Index) : None)))
            select port;
        Seq<(Socket Socket, PortPlacement Placement)> placedPorts = visiblePorts + placedFrames.Bind(static frame => frame.Ports);
        HashMap<Socket, PortPlacement> placements = placedPorts.Fold(HashMap<Socket, PortPlacement>(),
            static (map, entry) => map.TryAdd(entry.Socket, entry.Placement));
        SpatialIndex<ObstacleBox> obstacles = SpatialIndex.Of(
            visible.Map(static item => (item.Bounds, new ObstacleBox(item.Key, item.Bounds)))
            + frames.Filter(static frame => frame.Collapsed).Map(static frame => (Bounds: frame.Box, new ObstacleBox(frame.Key, frame.Box))));
        Seq<Wire> active = Snapshot.Wires.Filter(wire => !hidden.Find(wire.From.Node).Exists(frame => Within(wire, frame))).Strict();
        (float clearance, float hitWidth) = Options.WireSize(Cell);
        HashMap<Key, RoutedWire> wires = GraphRouter.RouteAll(active, SolvedGeometry.Anchors(Snapshot, placements),
            obstacles, Options.Routing, clearance, hitWidth, Options.Curve, cancellationToken);
        Seq<RoutedWire> orderedWires = active.Map(static wire => wire.Identity).Distinct().Choose(wires.Find).Strict();
        Seq<RoutedWire.Routed> routed = toSeq(orderedWires.OfType<RoutedWire.Routed>()).Strict();
        return new SolvedGeometry(positions, boxes, hidden,
            placedFrames.Fold(HashMap<Key, (SKRect Box, Seq<Key> Members, Seq<Socket> ExposedPorts)>(),
                static (map, frame) => map.TryAdd(frame.Key, (frame.Box, frame.Members, frame.Ports.Map(static port => port.Socket).Strict()))),
            placements, wires, SpatialIndex.Of(visible),
            SpatialIndex.Of(toSeq(placedPorts.AsEnumerable().DistinctBy(static port => port.Socket))
                .Map(static port => (SKRect.Create(port.Placement.Anchor, SKSize.Empty), port.Socket))),
            SpatialIndex.Of(routed.Map(static wire => (SKRect.Inflate(wire.Bounds, wire.HitRadius, wire.HitRadius), wire))),
            obstacles,
            (from wire in orderedWires.OfType<RoutedWire.NoRoute>()
             from owner in Seq(wire.From.Node, wire.To.Node).Map(node => hidden.Find(node).IfNone(node)).Distinct()
             select (owner, wire)).ToLookup(static item => item.owner, static item => item.wire),
            GraphBounds.Enclosing(visible.Map(static item => item.Bounds) + frames.Map(static frame => frame.Box) + routed.Map(static wire => wire.Bounds)),
            pinConflicts);

        Vector2 Normal(Port port, bool output) {
            Vector2 normal = port.Side.OutwardTangent(Flow, output);
            return port.Side == PortSide.Auto && Options.Reverses(Flow) ? -normal : normal;
        }

        Seq<(Socket Socket, PortPlacement Placement)> Perimeter(
            SKRect box, int rows, Option<Key> frame, Seq<(Socket Socket, Vector2 Normal, Option<int> Row)> ports)
            => toSeq(ports.GroupBy(static slot => slot.Normal)).Bind(side => {
                Seq<(Socket Socket, Vector2 Normal, Option<int> Row)> slots = toSeq(side).Strict();
                bool labeled = rows > 1 && side.Key.X is not 0f && slots.ForAll(static slot => slot.Row.IsSome);
                return slots.Map((slot, index) => {
                    float fraction = labeled ? (slot.Row.IfNone(index) + 1.5f) / rows : (index + 0.5f) / slots.Count;
                    Vector2 unit = Vector2.Lerp(new Vector2(fraction), (side.Key + Vector2.One) * 0.5f, Vector2.Abs(side.Key));
                    Vector2 at = Vector2.Lerp(box.Location, new Vector2(box.Right, box.Bottom), (unit - new Vector2(0.5f)) * Orientation + new Vector2(0.5f));
                    return (slot.Socket, new PortPlacement(at, side.Key * Orientation, unit, frame));
                });
            }).Strict();
    }

    internal HashMap<Key, Vector2> ComputePositions(CancellationToken cancellationToken = default) {
        cancellationToken.ThrowIfCancellationRequested();
        if (Snapshot.Nodes.ForAll(node => Options.Pinned.ContainsKey(node.Key)))
            return Options.Pinned;

        LayoutDirection direction = Options.EffectiveDirection(Flow);
        PhysicalAxis axis = direction is LayoutDirection.LeftToRight or LayoutDirection.RightToLeft ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;
        float heading = direction is LayoutDirection.RightToLeft or LayoutDirection.BottomToTop ? -1f : 1f;
        float layerGap = Options.LayerGap.Filter(static gap => gap is >= 0f and < float.PositiveInfinity).IfNone(axis.Of(Cell));
        float sliceGap = Options.SliceGap.Filter(static gap => gap is >= 0f and < float.PositiveInfinity).IfNone(axis.Cross.Of(Cell));
        bool layered = Options.Kind == GraphLayoutKind.Layered;
        IBidirectionalGraph<Key, SEquatableEdge<Key>> topology = Snapshot.Graph;
        HashMap<Key, Vector2> pins = toHashMap(toSeq(Sizes.Keys).Choose(key => Options.Pinned.Find(key).Map(at => (key, Mirrored(key, at)))));
        HashMap<Key, int> ranks = Snapshot.Nodes.Choose(node => (Options.Ranks.Find(node.Key) || node.Rank).Map(rank => (node.Key, Rank: rank)))
            .Fold(HashMap<Key, int>(), static (map, item) => map.TryAdd(item.Key, item.Rank));

        (Seq<Seq<Key>> coupled, Seq<Seq<Key>> free) = (Options.Kind == GraphLayoutKind.Circular || Options.Kind == GraphLayoutKind.Compound
            ? [toSeq(topology.Vertices).Strict()] : Snapshot.Islands).Partition(island => island.Exists(ranks.ContainsKey));
        Seq<Key> constrained = coupled.Flatten().Strict();
        HashMap<Key, long> layers = layered && !constrained.IsEmpty ? Layers() : ranks.Map(static rank => (long)rank);
        HashMap<long, (int Index, float Center)> bands = toSeq(layers.AsIterable().GroupBy(static pair => pair.Value, pair => axis.Of(SizeOf(pair.Key))).OrderBy(static row => row.Key))
            .Fold((Bands: HashMap<long, (int Index, float Center)>(), Next: 0L, End: 0f), (state, row) => {
                float extent = row.Max();
                float start = state.End + (state.Bands.IsEmpty ? 0L : row.Key - state.Next) * (axis.Of(Cell) + layerGap);
                return (state.Bands.Add(row.Key, (state.Bands.Count, start + extent * 0.5f)), row.Key + 1L, start + extent + layerGap);
            }).Bands;

        Seq<Seq<Key>> islands = constrained.IsEmpty ? free : [constrained, .. free];
        (Seq<HashMap<Key, Vector2>> anchored, Seq<HashMap<Key, Vector2>> loose) = islands.Filter(static island => island.Count > 1)
            .Map(Arranged).Strict().Partition(block => block.Keys.Exists(pins.ContainsKey));
        Seq<Key> isolated = islands.Choose(static island => island.Count is 1 ? island.Head : None).Filter(key => !pins.ContainsKey(key)).Strict();
        HashMap<Key, Vector2> held = anchored.Fold(pins, static (map, block) => map.TryAddRange(block.AsIterable()));
        HashMap<Key, Vector2> raw = Packed(isolated.IsEmpty ? loose : loose.Add(GridOf(isolated)), held);

        bool separate = Options.RemoveOverlaps && !(layered && pins.IsEmpty && ranks.IsEmpty);
        HashMap<Key, Vector2> placed = (separate
            ? GraphBounds.Separate(Snapshot.Nodes.Choose(node => raw.Find(node.Key).Map(at => (
                node.Key, SKRect.Create(at, new SKSize(SizeOf(node.Key))), node.Pinned || pins.ContainsKey(node.Key),
                layers.ContainsKey(node.Key) ? Some(axis.Cross) : None))).Strict(), axis.With(new Vector2(sliceGap), layerGap), cancellationToken)
            : raw).Map(Mirrored);
        Vector2 origin = pins.IsEmpty ? (Vector2)Extent(placed).Location : Vector2.Zero;
        return placed.Map(at => at - origin).AddOrUpdateRange(Options.Pinned.AsIterable());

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
            HashMap<Key, Vector2> solved = Options.Kind.Switch(island, layered: Stacked, tree: Tree, circular: Circular, force: Forced, compound: Stacked);
            HashMap<Key, Vector2> rows = toHashMap(island.Choose(key =>
                from at in solved.Find(key)
                from band in BandOf(key)
                select (key, axis.With(at, heading * band.Center - axis.Of(SizeOf(key)) * 0.5f))));
            Vector2 shift = Between(rows, solved);
            HashMap<Key, Vector2> snapped = solved.Map((key, at) => rows.Find(key).Map(row => row + shift).IfNone(at));
            Vector2 offset = Between(snapped, pins);
            return snapped.Map(at => at + offset);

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

            HashMap<Key, Vector2> Forced(Seq<Key> nodes)
                => Centered(nodes, (graph, sizes) => {
                    double span = Math.Sqrt(sizes.Values.Sum(static size => size.Width * size.Height)) + layerGap + sliceGap;
                    return new KKLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>(
                        graph, new KKLayoutParameters { Width = span, Height = span }) { Rand = new Random(0) };
                });

            Vector2 Between(HashMap<Key, Vector2> current, HashMap<Key, Vector2> desired) {
                Seq<Vector2> moves = island.Choose(key => from at in current.Find(key) from target in desired.Find(key) select target - at).Strict();
                return moves.Fold(Vector2.Zero, static (sum, move) => sum + move) / int.Max(1, moves.Count);
            }
        }

        Option<(int Index, float Center)> BandOf(Key key) => layers.Find(key).Bind(bands.Find);

        HashMap<Key, Vector2> Packed(Seq<HashMap<Key, Vector2>> blocks, HashMap<Key, Vector2> around) {
            SKRect taken = Extent(around);
            Vector2 start = around.IsEmpty ? Vector2.Zero : axis.With(taken.Location, axis.End(taken) + layerGap);
            Seq<(HashMap<Key, Vector2> Nodes, SKRect Box)> measured = blocks.Map(block => (block, Extent(block))).Strict();
            float wrapSpan = MathF.Sqrt(measured.Sum(static block => float.Max(1f, block.Box.Width * block.Box.Height))) * 1.4f;
            return measured.Fold((Placed: around, Cross: 0f, Main: 0f, Depth: 0f), (state, block) => {
                (float crossExtent, float mainExtent) = (axis.Cross.Of(block.Box.Size), axis.Of(block.Box.Size));
                bool wrap = state.Cross > 0f && state.Cross + crossExtent > wrapSpan;
                (float crossAt, float mainAt, float depth) = wrap ? (0f, state.Main + state.Depth + layerGap, 0f) : (state.Cross, state.Main, state.Depth);
                Vector2 offset = start + axis.With(new Vector2(crossAt), mainAt) - (Vector2)block.Box.Location;
                return (state.Placed.TryAddRange(block.Nodes.Map(at => at + offset).AsIterable()), crossAt + crossExtent + sliceGap, mainAt, float.Max(depth, mainExtent));
            }).Placed;
        }

        HashMap<Key, Vector2> GridOf(Seq<Key> keys) {
            int columns = (int)MathF.Ceiling(MathF.Sqrt(keys.Count));
            Seq<Seq<Key>> rows = toSeq(keys.Chunk(columns).Select(static row => toSeq(row))).Strict();
            Seq<float> across = toSeq(Enumerable.Range(0, columns).Select(column => rows.Choose(row => row.At(column)).Map(key => axis.Cross.Of(SizeOf(key))).Fold(0f, float.Max)))
                .Scan(0f, (at, width) => at + width + sliceGap).Strict();
            Seq<float> along = rows.Map(row => row.Map(key => axis.Of(SizeOf(key))).Fold(0f, float.Max)).Scan(0f, (at, height) => at + height + layerGap).Strict();
            return toHashMap(rows.Zip(along).Bind(row => row.First.Zip(across, (key, at) => (key, axis.With(new Vector2(at), row.Second)))));
        }

        HashMap<Key, Vector2> Stacked(Seq<Key> island) {
            const float PackageCell = 32f;
            float scale = PackageCell / float.Min(Cell.X, Cell.Y);
            HashMap<Key, string> names = toHashMap(island.Map(static (key, index) => (key, index.ToString(CultureInfo.InvariantCulture))));
            HashMap<Key, int> owners = Groups.Map(static (group, index) => (group.Members, Index: index))
                .Bind(static group => group.Members.Map(member => (Member: member, group.Index)))
                .Fold(HashMap<Key, int>(), static (map, pair) => map.TryAdd(pair.Member, pair.Index));
            Seq<Sugiyama.LayoutSubgraph> frames = layered ? [] : toSeq(island.Choose(key => from owner in owners.Find(key) from name in names.Find(key) select (owner, name))
                .GroupBy(static item => item.owner, static item => item.name)
                .Select(static frame => new Sugiyama.LayoutSubgraph(frame.Key.ToString(CultureInfo.InvariantCulture), "", [.. frame], []))).Strict();
            Sugiyama.LayoutGraph graph = new(
                axis.Map(horizontal: heading > 0f ? Sugiyama.LayoutDirection.LR : Sugiyama.LayoutDirection.RL,
                    vertical: heading > 0f ? Sugiyama.LayoutDirection.TD : Sugiyama.LayoutDirection.BT),
                [.. from key in island
                    from name in names.Find(key).ToSeq()
                    let size = SizeOf(key) * scale
                    select new Sugiyama.LayoutNode(name, size.X, size.Y)],
                [.. from key in island
                    from edge in toSeq(topology.OutEdges(key))
                    let span = layered
                        ? (from tail in BandOf(edge.Source) from head in BandOf(edge.Target) select head.Index - tail.Index).IfNone(1)
                        : 1
                    where edge.Source != edge.Target && span is not 0
                    from source in names.Find(span > 0 ? edge.Source : edge.Target).ToSeq()
                    from target in names.Find(span > 0 ? edge.Target : edge.Source).ToSeq()
                    select new Sugiyama.LayoutEdge(source, target, MinLength: int.Abs(span))],
                [.. frames]);
            Sugiyama.LayoutOptions settings = new() {
                Padding = 0d,
                NodeSpacing = sliceGap * scale,
                LayerSpacing = layerGap * scale,
                ComponentSpacing = sliceGap * scale,
                SeparateComponents = false,
                BalancedPlacement = true,
                UseModelOrderForRealNodes = true,
                CrossingRestarts = int.Max(0, Options.CrossingRestarts),
                GroupPadding = Cell.Y * scale,
                GroupHeaderHeight = 0d,
                CancellationToken = cancellationToken,
            };
            Sugiyama.LayoutResult result = layered ? Sugiyama.SugiyamaLayout.Compute(graph, settings) : Sugiyama.HierarchicalLayout.Compute(graph, settings);
            return toHashMap(toSeq(result.Nodes).Map(node => (
                island[int.Parse(node.Id, CultureInfo.InvariantCulture)], new Vector2((float)(node.X / scale), (float)(node.Y / scale)))));
        }

        HashMap<Key, Vector2> Centered(Seq<Key> island, Func<BidirectionalGraph<Key, SEquatableEdge<Key>>, System.Collections.Generic.Dictionary<Key, Size>,
            ILayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>> build) {
            ILayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>> algorithm = build(
                island.ToBidirectionalGraph(key => topology.OutEdges(key).Where(static edge => edge.Source != edge.Target), allowParallelEdges: false),
                island.ToDictionary(static key => key, key => new Size(SizeOf(key).X, SizeOf(key).Y)));
            cancellationToken.ThrowIfCancellationRequested();
            using CancellationTokenRegistration registration = cancellationToken.Register(algorithm.Abort);
            algorithm.Started += (_, _) => {
                if (cancellationToken.IsCancellationRequested)
                    algorithm.Abort();
            };
            algorithm.Compute();
            cancellationToken.ThrowIfCancellationRequested();
            return toHashMap(island.Map(key => {
                Vector2 center = algorithm.VerticesPositions.TryGetValue(key, out Point point) ? new Vector2((float)point.X, (float)point.Y) : Vector2.Zero;
                return (key, (Figure.Placeable(center) ? center : Vector2.Zero) - SizeOf(key) * 0.5f);
            }));
        }
    }
}

public sealed class GraphLayoutSession : IDisposable {
    private readonly Lock _gate = new();
    private (LayoutRequest Request, Option<Action> Notify)? _pending;
    private (LayoutRequest.GeometryKey Key, CancellationTokenSource Source)? _active;
    private bool _running;
    private bool _disposed;

    public GraphLayoutState State {
        get { lock (_gate) return field; }
        private set;
    } = new GraphLayoutState.Idle();

    public Option<SolvedGraphLayout> Current => State switch {
        GraphLayoutState.Idle => None,
        GraphLayoutState.Ready ready => ready.Layout,
        GraphLayoutState.Solving solving => solving.Previous,
        GraphLayoutState.Failed failed => failed.Previous,
    };

    public SolvedGraphLayout Resolve(
        GraphSnapshot snapshot, Vector2 cell, PlotPlane plane, PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> explicitPositions, GraphLayoutOptions options, Option<Action> onSolved = default) {
        LayoutRequest request = GraphLayoutSolver.Request(snapshot, cell, plane, flow, explicitPositions, options);
        lock (_gate) {
            ObjectDisposedException.ThrowIf(_disposed, this);
            return request.Cached.Match(Some: cached => {
                _pending = null;
                _active?.Source.Cancel();
                return Publish(snapshot, cached);
            }, None: () => Current.Match(Some: Enqueue, None: () => Publish(snapshot, request.Solve(CancellationToken.None))));
        }

        SolvedGraphLayout Enqueue(SolvedGraphLayout previous) {
            _pending = (request, onSolved);
            if (_active is { } active && active.Key != request.Key)
                active.Source.Cancel();

            State = new GraphLayoutState.Solving(previous);
            if (!_running) {
                _running = true;
                _ = Task.Run(Drain, CancellationToken.None);
            }

            return previous;
        }
    }

    private SolvedGraphLayout Publish(GraphSnapshot snapshot, SolvedGeometry geometry) {
        SolvedGraphLayout solved = new(snapshot, geometry);
        State = new GraphLayoutState.Ready(solved);
        return solved;
    }

    private void Drain() {
        while (true) {
            LayoutRequest request;
            CancellationTokenSource source;
            lock (_gate) {
                if (_disposed || _pending is not { } next) {
                    _running = false;
                    return;
                }

                request = next.Request;
                source = new CancellationTokenSource();
                _active = (request.Key, source);
            }

            Fin<SolvedGeometry> outcome = Try.lift(() => request.Solve(source.Token)).Run();
            Option<Action> notify;
            GraphLayoutState published;
            lock (_gate) {
                bool canceled = source.IsCancellationRequested;
                source.Dispose();
                _active = null;
                if (_disposed || canceled || _pending is not { } desired || desired.Request.Key != request.Key)
                    continue;

                _pending = null;
                notify = outcome.Bind(geometry => Try.lift(() => Publish(desired.Request.Snapshot, geometry)).Run())
                    .Match(Succ: _ => desired.Notify, Fail: fault => {
                        Current.Iter(previous => State = new GraphLayoutState.Failed(previous, fault));
                        return None;
                    });
                published = State;
            }

            notify.Iter(action => {
                _ = Try.lift(action).Run().IfFail(fault => {
                    lock (_gate)
                        if (!_disposed && ReferenceEquals(State, published))
                            Current.Iter(previous => State = new GraphLayoutState.Failed(previous, fault));
                    return unit;
                });
            });
        }
    }

    public void Dispose() {
        lock (_gate) {
            _disposed = true;
            _pending = null;
            _active?.Source.Cancel();
        }
    }
}
