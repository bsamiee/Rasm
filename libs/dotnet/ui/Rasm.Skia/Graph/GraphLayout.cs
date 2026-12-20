using System.Numerics;
using BitFaster.Caching.Lru;
using GraphShape;
using GraphShape.Algorithms.Layout;
using GraphShape.Algorithms.OverlapRemoval;
using QuikGraph;
using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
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
    public bool RemoveOverlaps { get; init; } = true;
    public RouteMode Routing { get; init; } = RouteMode.Cubic;
    public Option<float> Clearance { get; init; }
    public Option<float> HitWidth { get; init; }
    public HashMap<Key, int> Ranks { get; init; }
    public HashMap<Key, Vector2> Pinned { get; init; }

    public LayoutDirection EffectiveDirection(PhysicalAxis flow)
        => Direction.IfNone(() => flow.Map(horizontal: LayoutDirection.LeftToRight, vertical: LayoutDirection.TopToBottom));

    internal (float Clearance, float HitWidth) WireSize(Vector2 cell) {
        float extent = float.Min(cell.X, cell.Y);
        return (Clearance.IfNone(float.Max(0.1f, extent * 0.35f)), HitWidth.IfNone(float.Max(0.1f, extent * 0.25f)));
    }
}

public sealed record PlacedGraphNode(GraphNode Node, SKRect Box, Seq<PortAnchor> Ports, bool HiddenByCollapsedGroup);

public sealed record PlacedFrame(NodeFrame Frame, SKRect Box, bool Collapsed, Seq<Key> Members);

public sealed class SolvedGraphLayout {
    internal SolvedGraphLayout(
        GraphSnapshot snapshot,
        HashMap<Key, Vector2> positions,
        Seq<PlacedGraphNode> orderedNodes,
        HashMap<Socket, PortAnchor> ports,
        Seq<PlacedFrame> frames,
        HashMap<Key, RoutedWire> wires,
        SpatialIndex<ObstacleBox> obstacles) {
        Snapshot = snapshot;
        Positions = positions;
        OrderedNodes = orderedNodes.Strict();
        Nodes = toHashMap(OrderedNodes.Map(static placed => (placed.Node.Key, placed)));
        Ports = ports;
        Frames = frames.Strict();
        Wires = wires;
        Connections = snapshot.Wires.Fold(HashMap<Key, Wire>(), static (map, wire) => map.TryAdd(wire.Identity, wire));
        Attached = snapshot.Wires.Bind(static wire => wire.From == wire.To
                ? Seq((Socket: wire.From, wire))
                : Seq((Socket: wire.From, wire), (Socket: wire.To, wire)))
            .ToLookup(static pair => pair.Socket, static pair => pair.wire);
        Degrees = toHashMap(snapshot.Wires.Bind(static wire => wire.From.Node == wire.To.Node ? Seq(wire.From.Node) : Seq(wire.From.Node, wire.To.Node))
            .CountBy(static key => key).Select(static pair => (pair.Key, pair.Value)));
        ObstacleIndex = obstacles;
        Shown = OrderedNodes.Filter(static placed => !placed.HiddenByCollapsedGroup).Strict();
        NodeIndex = SpatialIndex.Of(Shown.Map(static placed => (placed.Box, placed.Node.Key)));
        PortIndex = SpatialIndex.Of(toSeq(ports.Values).Map(static port => (SKRect.Create(port.Anchor, SKSize.Empty), port.Socket)));
        WireIndex = SpatialIndex.Of(toSeq(wires.Values).Choose(static wire => wire is RoutedWire.Routed routed
            ? Some((SKRect.Inflate(routed.Bounds, routed.HitRadius, routed.HitRadius), routed)) : None));
        Unrouted = toSeq(wires.Values).OfType<RoutedWire.NoRoute>().SelectMany(static wire =>
            wire.From.Node == wire.To.Node ? Seq((wire.From.Node, wire)) : Seq((wire.From.Node, wire), (wire.To.Node, wire)))
            .ToLookup(static entry => entry.Node, static entry => entry.wire);
        Bounds = GraphBounds.Enclosing(Shown.Map(static placed => placed.Box) + Frames.Map(static frame => frame.Box));
    }

    internal GraphSnapshot Snapshot { get; }
    internal HashMap<Key, Wire> Connections { get; }
    internal ILookup<Socket, Wire> Attached { get; }
    internal HashMap<Key, int> Degrees { get; }
    private ILookup<Key, RoutedWire.NoRoute> Unrouted { get; }

    public long Revision => Snapshot.Revision;
    public HashMap<Key, Vector2> Positions { get; }
    public HashMap<Key, PlacedGraphNode> Nodes { get; }
    public Seq<PlacedGraphNode> OrderedNodes { get; }
    internal Seq<PlacedGraphNode> Shown { get; }
    public HashMap<Socket, PortAnchor> Ports { get; }
    public Seq<PlacedFrame> Frames { get; }
    public HashMap<Key, RoutedWire> Wires { get; }
    public SpatialIndex<Key> NodeIndex { get; }
    public SpatialIndex<Socket> PortIndex { get; }
    public SpatialIndex<RoutedWire.Routed> WireIndex { get; }
    public SpatialIndex<ObstacleBox> ObstacleIndex { get; }
    public Option<SKRect> Bounds { get; }

    public Seq<PlacedGraphNode> VisibleNodes(SKRect viewport)
        => NodeIndex.Query(viewport).Choose(Nodes.Find).Strict();

    public Seq<RoutedWire> VisibleWires(SKRect viewport)
        => WireIndex.Query(viewport).Map<RoutedWire>(static wire => wire) +
            toSeq(NodeIndex.Query(viewport).AsEnumerable().SelectMany(key => Unrouted[key]).DistinctBy(static wire => wire.WireId)).Map<RoutedWire>(static wire => wire);

    public Option<Key> HitNode(Vector2 world, float slop = 0f, Option<SKRect> clip = default)
        => Probe(world, slop, clip).Bind(box => NodeIndex.QueryEntries(box).Rev()
            .Find(entry => SKRect.Inflate(entry.Bounds, slop, slop).Contains(world)).Map(static entry => entry.Item));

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

    public RoutedWire RoutePreview(Key previewId, Socket from, Vector2 pointer, Option<Socket> snapTo, RouteMode mode, float clearance, float hitWidth)
        => Ports.Find(from).Match(
            Some: start => GraphRouter.RoutePreview(previewId, start, pointer, snapTo.Bind(Ports.Find), ObstacleIndex, mode, clearance, hitWidth),
            None: () => new RoutedWire.NoRoute(previewId, from, snapTo.IfNone(from), SkiaReason.Missing));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GraphBounds {
    public static Option<SKRect> Enclosing(Seq<SKRect> boxes, float margin = 0f)
        => boxes.Head.Map(first => SKRect.Inflate(boxes.Tail.Fold(first.Standardized, static (acc, box) => SKRect.Union(acc, box.Standardized)), margin, margin));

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

    public static HashMap<Key, Vector2> RemoveOverlaps(HashMap<Key, SKRect> boxes, float horizontalGap, float verticalGap) {
        if (boxes.Count <= 1)
            return boxes.Map(static box => new Vector2(box.Left, box.Top));

        System.Collections.Generic.Dictionary<Key, Rect> rects = boxes.AsIterable().ToDictionary(
            static pair => pair.Key,
            static pair => new Rect(pair.Value.Left, pair.Value.Top, float.Max(1e-3f, pair.Value.Width), float.Max(1e-3f, pair.Value.Height)));
        FSAAlgorithm<Key> fsa = new(rects, new OverlapRemovalParameters {
            HorizontalGap = float.Max(0f, horizontalGap),
            VerticalGap = float.Max(0f, verticalGap),
        });
        fsa.Compute();
        return toHashMap(fsa.Rectangles.Select(static pair => (pair.Key, new Vector2((float)pair.Value.X, (float)pair.Value.Y))));
    }
}

public static class GraphLayoutSolver {
    public static SolvedGraphLayout Solve(
        GraphSnapshot snapshot, Vector2 cell, PlotPlane plane, PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> explicitPositions, GraphLayoutOptions options)
        => Request(snapshot, cell, plane, flow, explicitPositions, options).Solve();

    public static bool TryGetCached(
        GraphSnapshot snapshot, Vector2 cell, PlotPlane plane, PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> explicitPositions, GraphLayoutOptions options, out SolvedGraphLayout? solved)
        => Request(snapshot, cell, plane, flow, explicitPositions, options).TryGetCached(out solved);

    public static HashMap<Key, Vector2> ComputePositions(
        GraphSnapshot snapshot, Vector2 cell, PlotPlane plane, PhysicalAxis flow, GraphLayoutOptions options)
        => Request(snapshot, cell, plane, flow, None, options).ComputePositions();

    internal static LayoutRequest Request(
        GraphSnapshot snapshot, Vector2 cell, PlotPlane plane, PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> explicitPositions, GraphLayoutOptions options)
        => new(snapshot, cell, flow, new Vector2(
            plane.Dimension(PhysicalAxis.Horizontal).Exists(static axis => axis.Domain.Span > 0f) ? 1f : -1f,
            plane.Dimension(PhysicalAxis.Vertical).Exists(static axis => axis.Domain.Span > 0f) ? -1f : 1f), explicitPositions, options);
}

internal sealed record LayoutRequest(
    GraphSnapshot Snapshot,
    Vector2 Cell,
    PhysicalAxis Flow,
    Vector2 Orientation,
    Option<HashMap<Key, Vector2>> ExplicitPositions,
    GraphLayoutOptions Options) {
    private static readonly FastConcurrentLru<LayoutRequest, SolvedGraphLayout> s_cache = new(capacity: 64);

    internal bool TryGetCached(out SolvedGraphLayout? solved) => s_cache.TryGet(this, out solved);

    internal SolvedGraphLayout Solve() => s_cache.GetOrAdd(this, static request => request.Compute());

    private Seq<(NodeFrame Frame, Seq<Key> Members)> Groups() {
        ILookup<Option<Key>, Key> grouped = Snapshot.Nodes.ToLookup(static node => node.Group, static node => node.Key);
        return Snapshot.Frames.Map(frame => (frame, frame switch {
            NodeFrame.Members members => members.Nodes,
            NodeFrame.Bounds => toSeq(grouped[Some(frame.Key)]),
        })).Strict();
    }

    private HashMap<Key, Vector2> Sizes() => toHashMap(Snapshot.Nodes.Map(node => (node.Key, node.Measure(Cell, Flow))));

    internal HashMap<Key, Vector2> ComputePositions() => ComputePositions(Sizes(), Groups());

    private SolvedGraphLayout Compute() {
        Seq<(NodeFrame Frame, Seq<Key> Members)> groups = Groups();
        HashMap<Key, Vector2> sizes = Sizes();
        HashMap<Key, Vector2> fixedPositions = ExplicitPositions.IfNone([]);
        HashMap<Key, Vector2> positions = Snapshot.Nodes.ForAll(node => fixedPositions.ContainsKey(node.Key))
            ? fixedPositions
            : ComputePositions(sizes, groups).AddOrUpdateRange(fixedPositions.AsIterable());
        HashMap<Key, SKRect> boxes = sizes.Map((key, size) => SKRect.Create(positions.Find(key).IfNone(Vector2.Zero), new SKSize(size)));
        Seq<PlacedFrame> frames = groups.Choose(group => group.Frame.Framed(boxes, Cell.Y).Map(raw => {
            SKRect frame = group.Frame.Collapsed
                ? SKRect.Create(raw.Left, raw.Top, float.Clamp(raw.Width, Cell.X, Cell.X * 1.5f), Cell.Y)
                : raw;
            return new PlacedFrame(group.Frame, frame, group.Frame.Collapsed, group.Members);
        })).Strict();
        HashMap<Key, PlacedFrame> collapsed = frames.Filter(static frame => frame.Collapsed)
            .Bind(static frame => frame.Members.Map(member => (member, frame)))
            .Fold(HashMap<Key, PlacedFrame>(), static (map, pair) => map.TryAdd(pair.member, pair.frame));

        Seq<PlacedGraphNode> nodes = Snapshot.Nodes.Map(node => {
            SKRect box = boxes[node.Key];
            int rows = node.Rows(Flow);
            Seq<PortAnchor> anchors = (from slot in node.Slots
                                       let side = slot.Port.Side
                                       let normal = side.OutwardTangent(Flow, slot.Output)
                                       let offset = side == PortSide.Auto && rows > 1
                                           ? (slot.Index + 1.5f) / rows
                                           : (slot.Index + 0.5f) / slot.Count
                                       let unit = Vector2.Lerp(new Vector2(offset), (normal + Vector2.One) * 0.5f, Vector2.Abs(normal))
                                       let anchor = At(box, unit)
                                       select new PortAnchor(new Socket(node.Key, slot.Port.Key), slot.Port, slot.Direction, anchor, normal * Orientation, unit)).Strict();
            return new PlacedGraphNode(node, box, anchors, collapsed.ContainsKey(node.Key));
        }).Strict();

        HashMap<Socket, PortAnchor> ports = nodes.Bind(node => collapsed.Find(node.Node.Key).Match(
            Some: frame => node.Ports.Map(port => port with { Anchor = At(frame.Box, port.Unit), CollapsedFrame = frame.Frame.Key }),
            None: () => node.Ports)).Fold(HashMap<Socket, PortAnchor>(), static (map, port) => map.TryAdd(port.Socket, port));
        Seq<ObstacleBox> solids = nodes.Filter(static node => !node.HiddenByCollapsedGroup).Map(static node => new ObstacleBox(node.Node.Key, node.Box))
            + frames.Filter(static frame => frame.Collapsed).Map(static frame => new ObstacleBox(frame.Frame.Key, frame.Box));
        SpatialIndex<ObstacleBox> obstacles = SpatialIndex.Of(solids.Map(static solid => (solid.Bounds, solid)));
        (float clearance, float hitWidth) = Options.WireSize(Cell);
        HashMap<Key, RoutedWire> wires = GraphRouter.RouteAll(Snapshot.Wires, ports, obstacles, Options.Routing, clearance, hitWidth);
        return new SolvedGraphLayout(Snapshot, positions, nodes, ports, frames, wires, obstacles);
    }

    private Vector2 At(SKRect box, Vector2 unit)
        => Vector2.Lerp(box.Location, new Vector2(box.Right, box.Bottom), (unit - new Vector2(0.5f)) * Orientation + new Vector2(0.5f));

    private HashMap<Key, Vector2> ComputePositions(HashMap<Key, Vector2> sizes, Seq<(NodeFrame Frame, Seq<Key> Members)> groups) {
        if (Snapshot.Nodes.IsEmpty)
            return [];

        LayoutDirection direction = Options.EffectiveDirection(Flow);
        float layerGap = Options.LayerGap.IfNone(Flow.Of(Cell));
        float sliceGap = Options.SliceGap.IfNone(Flow.Cross.Of(Cell));
        System.Collections.Generic.Dictionary<Key, Size> measurements = sizes.AsIterable()
            .ToDictionary(static pair => pair.Key, static pair => new Size(pair.Value.X, pair.Value.Y));
        ILookup<Key, SEquatableEdge<Key>> edges = Snapshot.Wires
            .Map(static wire => new SEquatableEdge<Key>(wire.From.Node, wire.To.Node))
            .Filter(edge => edge.Source != edge.Target && sizes.ContainsKey(edge.Source) && sizes.ContainsKey(edge.Target))
            .Distinct().ToLookup(static edge => edge.Source);
        BidirectionalGraph<Key, SEquatableEdge<Key>> graph = Snapshot.Nodes.Map(static node => node.Key)
            .ToBidirectionalGraph(key => edges[key], allowParallelEdges: false);

        System.Collections.Generic.IDictionary<Key, Point> centers = Options.Kind.Switch(
            (graph, measurements, direction, layerGap, sliceGap, groups, Cell, Options.Routing),
            layered: static s => Run(new SugiyamaLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>(
                s.graph, s.measurements, new SugiyamaLayoutParameters {
                    Direction = s.direction,
                    LayerGap = s.layerGap,
                    SliceGap = s.sliceGap,
                    EdgeRouting = s.Routing == RouteMode.Orthogonal ? SugiyamaEdgeRouting.Orthogonal : SugiyamaEdgeRouting.Traditional,
                }) { Rand = new Random(0) }),
            tree: static s => Run(new SimpleTreeLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>(
                s.graph, s.measurements, new SimpleTreeLayoutParameters {
                    Direction = s.direction,
                    LayerGap = s.layerGap,
                    VertexGap = s.sliceGap,
                    SpanningTreeGeneration = SpanningTreeGeneration.BFS,
                }) { Rand = new Random(0) }),
            circular: static s => Run(new CircularLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>(
                s.graph, s.measurements, new CircularLayoutParameters()) { Rand = new Random(0) }),
            force: static s => {
                double span = Math.Max(100d, s.graph.VertexCount * Math.Max(s.Cell.X, s.Cell.Y));
                return Run(new KKLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>(
                    s.graph, new KKLayoutParameters { Width = span, Height = span, MaxIterations = 120, DisconnectedMultiplier = 0.6d }) { Rand = new Random(0) });
            },
            compound: static s => {
                CompoundGraph<Key, SEquatableEdge<Key>> compound = new(s.graph);
                foreach ((NodeFrame frame, Seq<Key> members) in s.groups) {
                    Seq<Key> children = members.Filter(key => s.graph.ContainsVertex(key) && !compound.IsChildVertex(key)).Strict();
                    if (!children.IsEmpty && compound.AddVertex(frame.Key))
                        _ = compound.AddChildVertexRange(frame.Key, children.Distinct());
                }

                double gap = s.sliceGap * 0.5d;
                Thickness border = new(gap, gap, gap, gap);
                Size cell = new(s.Cell.X, s.Cell.Y);
                return Run(new CompoundFDPLayoutAlgorithm<Key, SEquatableEdge<Key>, CompoundGraph<Key, SEquatableEdge<Key>>>(
                    compound,
                    compound.Vertices.ToDictionary(static key => key, key => s.measurements.TryGetValue(key, out Size size) ? size : cell),
                    compound.Vertices.ToDictionary(static key => key, key => compound.IsCompoundVertex(key) ? border : default),
                    compound.Vertices.ToDictionary(static key => key, static _ => CompoundVertexInnerLayoutType.Automatic),
                    new CompoundFDPLayoutParameters { IdealEdgeLength = Math.Max(1d, s.layerGap + s.sliceGap) }) { Rand = new Random(0) });
            });

        float stride = (Flow.Of(Cell) + layerGap) * (direction is LayoutDirection.RightToLeft or LayoutDirection.BottomToTop ? -1f : 1f);
        HashMap<Key, Vector2> placed = toHashMap(from node in Snapshot.Nodes
                                                 let center = centers[node.Key]
                                                 let corner = new Vector2(Finite(center.X), Finite(center.Y)) * Orientation - sizes.Find(node.Key).IfNone(Cell) * 0.5f
                                                 let rank = Options.Ranks.Find(node.Key) || node.Rank
                                                 select (node.Key, rank.Map(step => Flow.With(corner, step * stride)).IfNone(corner)));
        HashMap<Key, Vector2> pinned = placed.AddOrUpdateRange(Options.Pinned.AsIterable());
        if (!Options.RemoveOverlaps || Options.Kind == GraphLayoutKind.Layered || pinned.Count <= 1)
            return pinned;

        HashMap<Key, SKRect> boxes = sizes.Map((key, size) => SKRect.Create(pinned[key], new SKSize(size)));
        HashSet<Key> locked = toHashSet(Snapshot.Nodes.Filter(static node => node.Pinned).Map(static node => node.Key)).Union(Options.Pinned.Keys);
        return GraphBounds.RemoveOverlaps(boxes, sliceGap * 0.5f, sliceGap * 0.5f)
            .Map((key, position) => locked.Contains(key) ? pinned[key] : position);

        static float Finite(double value) => float.IsFinite((float)value) ? (float)value : 0f;

        static System.Collections.Generic.IDictionary<Key, Point> Run(
            ILayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>> algorithm) {
            algorithm.Compute();
            return algorithm.VerticesPositions;
        }
    }
}

public sealed class GraphLayoutSession : IDisposable {
    private readonly Lock _gate = new();
    private readonly CancellationTokenSource _shutdown = new();
    private SolvedGraphLayout? _current;
    private LayoutRequest? _pending;

    public Option<SolvedGraphLayout> Current {
        get {
            lock (_gate)
                return Optional(_current);
        }
    }

    public SolvedGraphLayout Resolve(
        GraphSnapshot snapshot, Vector2 cell, PlotPlane plane, PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> explicitPositions, GraphLayoutOptions options, Option<Action> onSolved = default) {
        LayoutRequest request = GraphLayoutSolver.Request(snapshot, cell, plane, flow, explicitPositions, options);
        lock (_gate) {
            if (request.TryGetCached(out SolvedGraphLayout? hit) && hit is not null) {
                _pending = null;
                _current = hit;
            } else if (_current is null) {
                _current = request.Solve();
            } else if (!_shutdown.IsCancellationRequested && _pending != request) {
                _pending = request;
                _ = Task.Run(Publish, _shutdown.Token);
            }

            return _current;
        }

        void Publish() {
            try {
                lock (_gate)
                    if (!ReferenceEquals(_pending, request))
                        return;

                SolvedGraphLayout solved = request.Solve();
                lock (_gate) {
                    if (!ReferenceEquals(_pending, request))
                        return;
                    _pending = null;
                    _current = solved;
                }
            } finally {
                lock (_gate)
                    if (ReferenceEquals(_pending, request))
                        _pending = null;
            }

            onSolved.Iter(static notify => notify());
        }
    }

    public void Dispose() {
        lock (_gate) {
            if (_shutdown.IsCancellationRequested)
                return;
            _pending = null;
            _shutdown.Cancel();
            _shutdown.Dispose();
        }
    }
}
