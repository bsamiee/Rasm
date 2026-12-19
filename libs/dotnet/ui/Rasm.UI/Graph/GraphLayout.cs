using System.Numerics;
using BitFaster.Caching.Lru;
using GraphShape;
using GraphShape.Algorithms.Layout;
using GraphShape.Algorithms.OverlapRemoval;
using QuikGraph;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using SkiaSharp;

namespace Rasm.UI.Graph;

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
}

public sealed record PlacedGraphNode(GraphNode Node, SKRect Box, Seq<PortAnchor> Ports, bool HiddenByCollapsedGroup);

public sealed record PlacedFrame(NodeFrame Frame, SKRect Box, bool Collapsed, Seq<Key> Members);

public sealed class SolvedGraphLayout {
    internal SolvedGraphLayout(
        long revision,
        HashMap<Key, Vector2> positions,
        Seq<PlacedGraphNode> orderedNodes,
        HashMap<Socket, PortAnchor> ports,
        Seq<PlacedFrame> frames,
        HashMap<Key, RoutedWire> wires,
        SpatialIndex<ObstacleBox> obstacles) {
        Revision = revision;
        Positions = positions;
        OrderedNodes = orderedNodes.Strict();
        Nodes = toHashMap(OrderedNodes.Map(static placed => (placed.Node.Key, placed)));
        Ports = ports;
        Frames = frames.Strict();
        Wires = wires;
        ObstacleIndex = obstacles;
        NodeIndex = SpatialIndex.Of(OrderedNodes.Filter(static placed => !placed.HiddenByCollapsedGroup).Map(static placed => (placed.Box, placed.Node.Key)));
        PortIndex = SpatialIndex.Of(toSeq(ports.Values).Map(static port => (SKRect.Create(port.Anchor.X, port.Anchor.Y, 0f, 0f), port.Socket)));
        WireIndex = SpatialIndex.Of(toSeq(wires.Values).Choose(static wire => wire is RoutedWire.Routed routed ? Some((routed.Bounds, routed)) : None));
        Bounds = GraphBounds.Enclosing(OrderedNodes.Filter(static placed => !placed.HiddenByCollapsedGroup).Map(static placed => placed.Box)
            + Frames.Map(static frame => frame.Box));
    }

    public long Revision { get; }
    public HashMap<Key, Vector2> Positions { get; }
    public HashMap<Key, PlacedGraphNode> Nodes { get; }
    public Seq<PlacedGraphNode> OrderedNodes { get; }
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

    public Seq<RoutedWire> VisibleWires(SKRect viewport) {
        HashSet<Key> visibleNodes = toHashSet(NodeIndex.Query(viewport));
        HashSet<Key> seen = toHashSet(WireIndex.Query(viewport).Map(static routed => routed.WireId));
        return toSeq(Wires.Values).Filter(wire => seen.Contains(wire.WireId)
            || (wire is RoutedWire.NoRoute && (visibleNodes.Contains(wire.From.Node) || visibleNodes.Contains(wire.To.Node)))).Strict();
    }

    public Option<Key> HitNode(Vector2 world, float slop = 0f, Option<SKRect> clip = default) {
        if (!Figure.Placeable(world) || !float.IsFinite(slop) || slop < 0f || clip.Exists(rect => !rect.Contains(world.X, world.Y)))
            return None;

        SKRect probe = SKRect.Inflate(SKRect.Create(world.X, world.Y, 0f, 0f), slop, slop);
        return NodeIndex.Query(probe).Rev().Find(key => Nodes.Find(key).Exists(placed =>
            !placed.HiddenByCollapsedGroup && SKRect.Inflate(placed.Box, slop, slop).Contains(world.X, world.Y)));
    }

    public Option<Socket> HitPort(Vector2 world, float radius, Option<SKRect> clip = default) {
        if (!Figure.Placeable(world) || !float.IsFinite(radius) || radius < 0f || clip.Exists(rect => !rect.Contains(world.X, world.Y)))
            return None;

        SKRect probe = SKRect.Inflate(SKRect.Create(world.X, world.Y, 0f, 0f), radius, radius);
        float maxSq = radius * radius;
        return toSeq(PortIndex.Query(probe).Choose(socket => Ports.Find(socket).Map(anchor => (anchor.Socket, DistSq: Vector2.DistanceSquared(anchor.Anchor, world))))
            .Filter(held => held.DistSq <= maxSq)
            .OrderBy(static held => held.DistSq))
            .Head.Map(static held => held.Socket);
    }

    public Option<RoutedWire.Routed> HitWire(Vector2 world, float slop = 0f, Option<SKRect> clip = default) {
        if (!Figure.Placeable(world) || !float.IsFinite(slop) || slop < 0f || clip.Exists(rect => !rect.Contains(world.X, world.Y)))
            return None;

        float searchRadius = float.Max(1f, slop + 16f);
        SKRect probe = SKRect.Inflate(SKRect.Create(world.X, world.Y, 0f, 0f), searchRadius, searchRadius);
        return toSeq(WireIndex.Query(probe).Rev()
            .Filter(wire => wire.Hits(world, slop))
            .Map(wire => (Wire: wire, Distance: wire.DistanceTo(world)))
            .OrderBy(static held => held.Distance))
            .Head.Map(static held => held.Wire);
    }

    public RoutedWire RoutePreview(Key previewId, Socket from, Vector2 pointer, Option<Socket> snapTo, RouteMode mode, float clearance, float hitWidth)
        => Ports.Find(from).Match(
            Some: start => GraphRouter.RoutePreview(previewId, start, pointer, snapTo.Bind(Ports.Find), ObstacleIndex, mode, clearance, hitWidth),
            None: () => new RoutedWire.NoRoute(previewId, from, snapTo.IfNone(from), UIReason.Missing));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GraphBounds {
    public static Option<SKRect> Enclosing(Seq<SKRect> boxes, float margin = 0f)
        => boxes.Head.Map(first => SKRect.Inflate(boxes.Tail.Fold(first.Standardized, static (acc, box) => SKRect.Union(acc, box.Standardized)), margin, margin));

    public static HashMap<Key, Vector2> Aligned(HashMap<Key, SKRect> boxes, Seq<Key> targets, PhysicalAxis axis, AlignEdge edge) {
        Seq<(Key Key, SKRect Box)> items = targets.Choose(key => boxes.Find(key).Map(box => (key, box.Standardized))).Strict();
        return Enclosing(items.Map(static item => item.Box)).Match(
            Some: common => toHashMap(items.Map(item => {
                float position = edge.Switch(
                    (Common: common, Box: item.Box, Axis: axis),
                    leading: static held => held.Axis.Of(held.Common.Location),
                    center: static held => held.Axis.Of(held.Common.Location) + (held.Axis.Of(held.Common.Size) - held.Axis.Of(held.Box.Size)) * 0.5f,
                    trailing: static held => held.Axis.End(held.Common) - held.Axis.Of(held.Box.Size));
                Vector2 shifted = axis.With(new Vector2(item.Box.Left, item.Box.Top), position);
                return (item.Key, shifted);
            })),
            None: static () => HashMap<Key, Vector2>());
    }

    public static HashMap<Key, Vector2> Distributed(HashMap<Key, SKRect> boxes, Seq<Key> targets, PhysicalAxis axis) {
        Seq<(Key Key, SKRect Box)> ordered = toSeq(targets.Choose(key => boxes.Find(key).Map(box => (key, box.Standardized)))
            .OrderBy(item => axis.Of(item.Item2.Location))).Strict();
        if (ordered.Count <= 2)
            return toHashMap(ordered.Map(static item => (item.Key, new Vector2(item.Box.Left, item.Box.Top))));

        float start = axis.Of(ordered[0].Box.Location);
        float end = axis.End(ordered[^1].Box);
        float totalExtent = ordered.Sum(item => axis.Of(item.Box.Size));
        float gap = (end - start - totalExtent) / (ordered.Count - 1);
        return toHashMap(ordered.Fold((Cursor: start, Placed: Seq<(Key Key, Vector2 At)>()), (acc, item) => {
            Vector2 at = axis.With(new Vector2(item.Box.Left, item.Box.Top), acc.Cursor);
            return (acc.Cursor + axis.Of(item.Box.Size) + gap, acc.Placed.Add((item.Key, at)));
        }).Placed);
    }

    public static HashMap<Key, Vector2> RemoveOverlaps(HashMap<Key, SKRect> boxes, float horizontalGap, float verticalGap) {
        if (boxes.Count <= 1)
            return toHashMap(boxes.AsIterable().Map(static pair => (pair.Key, new Vector2(pair.Value.Left, pair.Value.Top))));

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
    private static readonly FastConcurrentLru<LayoutSolveKey, SolvedGraphLayout> s_cache = new(capacity: 64);

    public static SolvedGraphLayout Solve(
        GraphSnapshot snapshot,
        Vector2 cell,
        PlotPlane plane,
        PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> explicitPositions,
        GraphLayoutOptions options) {
        bool risingX = Rising(plane, PhysicalAxis.Horizontal);
        bool risingY = Rising(plane, PhysicalAxis.Vertical);
        LayoutSolveKey cacheKey = KeyOf(snapshot, cell, plane, flow, explicitPositions, options);
        return s_cache.GetOrAdd(cacheKey, _ => Compute(snapshot, cell, flow, risingX, risingY, explicitPositions, options));
    }

    public static bool TryGetCached(
        GraphSnapshot snapshot,
        Vector2 cell,
        PlotPlane plane,
        PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> explicitPositions,
        GraphLayoutOptions options,
        out SolvedGraphLayout? solved) {
        LayoutSolveKey cacheKey = KeyOf(snapshot, cell, plane, flow, explicitPositions, options);
        return s_cache.TryGet(cacheKey, out solved);
    }

    public static HashMap<Key, Vector2> ComputePositions(
        GraphSnapshot snapshot,
        Vector2 cell,
        PlotPlane plane,
        PhysicalAxis flow,
        GraphLayoutOptions options)
        => ComputeAutomaticPositions(snapshot, cell, flow, Rising(plane, PhysicalAxis.Horizontal), Rising(plane, PhysicalAxis.Vertical), options);

    private static SolvedGraphLayout Compute(
        GraphSnapshot snapshot,
        Vector2 cell,
        PhysicalAxis flow,
        bool risingX,
        bool risingY,
        Option<HashMap<Key, Vector2>> explicitPositions,
        GraphLayoutOptions options) {
        HashMap<Key, Vector2> positions = explicitPositions.Match(
            Some: held => snapshot.Nodes.ForAll(node => held.ContainsKey(node.Key))
                ? held
                : ComputeAutomaticPositions(snapshot, cell, flow, risingX, risingY, options).AddOrUpdateRange(held.AsIterable()),
            None: () => ComputeAutomaticPositions(snapshot, cell, flow, risingX, risingY, options));

        HashSet<Key> collapsedMembers = toHashSet(snapshot.Frames
            .Filter(static frame => frame.Collapsed)
            .Bind(frame => frame switch {
                NodeFrame.Members members => members.Nodes,
                NodeFrame.Bounds => snapshot.Nodes.Filter(node => node.Group == Some(frame.Key)).Map(static node => node.Key),
            }));

        Seq<PlacedGraphNode> placedNodes = snapshot.Nodes.Map(node => {
            Vector2 size = NodeSize(node, cell, flow);
            Vector2 pos = positions.Find(node.Key).IfNone(Vector2.Zero);
            SKRect box = SKRect.Create(pos.X, pos.Y, size.X, size.Y);
            bool hidden = collapsedMembers.Contains(node.Key);
            int rows = node.Collapsed ? 1 : flow == PhysicalAxis.Horizontal ? 1 + int.Max(node.Inputs.Count, node.Outputs.Count) : 1;
            Seq<PortAnchor> anchors = (from side in Seq((Ports: node.Inputs, Output: false), (Ports: node.Outputs, Output: true))
                                       from held in side.Ports.Map(static (port, index) => (Port: port, Index: index))
                                       let direction = held.Port.Direction.IfNone(side.Output ? PortDirection.Output : PortDirection.Input)
                                       let count = int.Max(1, side.Ports.Count)
                                       let portSide = held.Port.Side
                                       let unit = portSide.Switch(
                                           (Flow: flow, Output: side.Output, Index: held.Index, Count: count, Rows: rows, Collapsed: node.Collapsed),
                                           auto: static s => s.Flow.Cross.With(
                                               s.Flow.With(Vector2.Zero, s.Output ? 1f : 0f),
                                               s.Collapsed ? (s.Index + 0.5f) / s.Count
                                                   : s.Flow == PhysicalAxis.Horizontal ? (s.Index + 1.5f) / s.Rows : (s.Index + 0.5f) / s.Count),
                                           leading: static s => new Vector2(0f, (s.Index + 0.5f) / s.Count),
                                           trailing: static s => new Vector2(1f, (s.Index + 0.5f) / s.Count),
                                           top: static s => new Vector2((s.Index + 0.5f) / s.Count, 0f),
                                           bottom: static s => new Vector2((s.Index + 0.5f) / s.Count, 1f))
                                       let anchor = new Vector2(
                                           risingX ? float.Lerp(box.Left, box.Right, unit.X) : float.Lerp(box.Right, box.Left, unit.X),
                                           risingY ? float.Lerp(box.Top, box.Bottom, 1f - unit.Y) : float.Lerp(box.Bottom, box.Top, 1f - unit.Y))
                                       let rawTangent = portSide.OutwardTangent(flow, side.Output)
                                       let tangent = new Vector2(risingX ? rawTangent.X : -rawTangent.X, risingY ? -rawTangent.Y : rawTangent.Y)
                                       select new PortAnchor(new Socket(node.Key, held.Port.Key), held.Port, direction, anchor, tangent, unit)).Strict();
            return new PlacedGraphNode(node, box, anchors, hidden);
        }).Strict();

        HashMap<Key, SKRect> nodeBoxes = placedNodes.Fold(HashMap<Key, SKRect>(), static (map, held) => map.TryAdd(held.Node.Key, held.Box));
        Seq<PlacedFrame> placedFrames = snapshot.Frames.Choose(frame => {
            Seq<Key> members = frame switch {
                NodeFrame.Members list => list.Nodes,
                NodeFrame.Bounds => snapshot.Nodes.Filter(node => node.Group == Some(frame.Key)).Map(static node => node.Key),
            };
            Option<SKRect> box = frame.Framed(nodeBoxes, cell.Y).Map(raw => frame.Collapsed
                ? SKRect.Create(raw.Left, raw.Top, float.Max(cell.X, float.Min(raw.Width, cell.X * 1.5f)), cell.Y)
                : raw);
            return box.Map(rect => new PlacedFrame(frame, rect, frame.Collapsed, members));
        }).Strict();

        HashMap<Key, PlacedFrame> collapsedByMember = placedFrames
            .Filter(static frame => frame.Collapsed)
            .Bind(static frame => frame.Members.Map(member => (member, frame)))
            .Fold(HashMap<Key, PlacedFrame>(), static (map, pair) => map.TryAdd(pair.member, pair.frame));

        HashMap<Socket, PortAnchor> ports = placedNodes.Bind(held => held.Ports.Map(anchor => {
            if (!held.HiddenByCollapsedGroup)
                return (anchor.Socket, anchor);
            return collapsedByMember.Find(held.Node.Key).Match(
                Some: group => {
                    Vector2 edgePoint = anchor.Direction.CanEmit
                        ? new Vector2(group.Box.Right, group.Box.MidY)
                        : new Vector2(group.Box.Left, group.Box.MidY);
                    return (anchor.Socket, anchor with { Anchor = edgePoint });
                },
                None: () => (anchor.Socket, anchor));
        })).Fold(HashMap<Socket, PortAnchor>(), static (map, pair) => map.TryAdd(pair.Socket, pair.anchor));

        SpatialIndex<ObstacleBox> obstacles = SpatialIndex.Of(
            placedNodes.Filter(static held => !held.HiddenByCollapsedGroup).Map(static held => (held.Box, new ObstacleBox(held.Node.Key, held.Box)))
            + placedFrames.Filter(static held => held.Collapsed).Map(static held => (held.Box, new ObstacleBox(held.Frame.Key, held.Box))));

        float clearance = options.Clearance.IfNone(() => float.Max(0.1f, float.Min(cell.X, cell.Y) * 0.35f));
        float hitWidth = options.HitWidth.IfNone(() => float.Max(0.1f, float.Min(cell.X, cell.Y) * 0.25f));
        HashMap<Key, RoutedWire> routed = GraphRouter.RouteAll(snapshot.Wires, ports, obstacles, options.Routing, clearance, hitWidth);
        return new SolvedGraphLayout(snapshot.Revision, positions, placedNodes, ports, placedFrames, routed, obstacles);
    }

    private static HashMap<Key, Vector2> ComputeAutomaticPositions(
        GraphSnapshot snapshot,
        Vector2 cell,
        PhysicalAxis flow,
        bool risingX,
        bool risingY,
        GraphLayoutOptions options) {
        if (snapshot.Nodes.IsEmpty)
            return HashMap<Key, Vector2>();

        HashMap<Key, Vector2> sizes = toHashMap(snapshot.Nodes.Map(node => (node.Key, NodeSize(node, cell, flow))));
        LayoutDirection direction = options.EffectiveDirection(flow);
        float layerGap = options.LayerGap.IfNone(() => flow.Of(cell));
        float sliceGap = options.SliceGap.IfNone(() => flow.Cross.Of(cell));
        System.Collections.Generic.Dictionary<Key, Size> gsSizes = sizes.AsIterable()
            .ToDictionary(static held => held.Key, static held => new Size(held.Value.X, held.Value.Y));
        ILookup<Key, SEquatableEdge<Key>> edges = snapshot.Wires
            .Map(static wire => new SEquatableEdge<Key>(wire.From.Node, wire.To.Node))
            .Filter(edge => edge.Source != edge.Target && sizes.ContainsKey(edge.Source) && sizes.ContainsKey(edge.Target))
            .Distinct()
            .ToLookup(static edge => edge.Source);
        BidirectionalGraph<Key, SEquatableEdge<Key>> graph = snapshot.Nodes
            .Map(static node => node.Key)
            .ToBidirectionalGraph(key => edges[key], allowParallelEdges: false);

        System.Collections.Generic.IDictionary<Key, Point> raw = options.Kind.Switch<System.Collections.Generic.IDictionary<Key, Point>>(
            layered: () => {
                SugiyamaLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>> algo = new(
                    graph,
                    gsSizes,
                    new SugiyamaLayoutParameters {
                        Direction = direction,
                        LayerGap = layerGap,
                        SliceGap = sliceGap,
                        EdgeRouting = options.Routing == RouteMode.Orthogonal ? SugiyamaEdgeRouting.Orthogonal : SugiyamaEdgeRouting.Traditional,
                    }) { Rand = new Random(0) };
                algo.Compute();
                return algo.VerticesPositions;
            },
            tree: () => {
                SimpleTreeLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>> algo = new(
                    graph,
                    gsSizes,
                    new SimpleTreeLayoutParameters {
                        Direction = direction,
                        LayerGap = layerGap,
                        VertexGap = sliceGap,
                        SpanningTreeGeneration = SpanningTreeGeneration.BFS,
                    }) { Rand = new Random(0) };
                algo.Compute();
                return algo.VerticesPositions;
            },
            circular: () => {
                CircularLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>> algo = new(
                    graph,
                    gsSizes,
                    new CircularLayoutParameters()) { Rand = new Random(0) };
                algo.Compute();
                return algo.VerticesPositions;
            },
            force: () => {
                double span = Math.Max(100d, snapshot.Nodes.Count * Math.Max(cell.X, cell.Y));
                KKLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>> algo = new(
                    graph,
                    new KKLayoutParameters {
                        Width = span,
                        Height = span,
                        MaxIterations = 120,
                        DisconnectedMultiplier = 0.6d,
                    }) { Rand = new Random(0) };
                algo.Compute();
                return algo.VerticesPositions;
            },
            compound: () => {
                CompoundGraph<Key, SEquatableEdge<Key>> compound = new(graph);
                System.Collections.Generic.Dictionary<Key, Size> compoundSizes = new(gsSizes);
                System.Collections.Generic.Dictionary<Key, Thickness> borders = snapshot.Nodes.ToDictionary(static node => node.Key, static _ => new Thickness(0d, 0d, 0d, 0d));
                System.Collections.Generic.Dictionary<Key, CompoundVertexInnerLayoutType> inner = snapshot.Nodes
                    .ToDictionary(static node => node.Key, static _ => CompoundVertexInnerLayoutType.Automatic);
                foreach (NodeFrame frame in snapshot.Frames) {
                    Seq<Key> members = frame switch {
                        NodeFrame.Members list => list.Nodes.Filter(sizes.ContainsKey).Strict(),
                        NodeFrame.Bounds => snapshot.Nodes.Filter(node => node.Group == Some(frame.Key)).Map(static node => node.Key).Strict(),
                    };
                    if (members.IsEmpty || compound.ContainsVertex(frame.Key))
                        continue;
                    _ = compound.AddVertex(frame.Key);
                    compoundSizes[frame.Key] = new Size(cell.X, cell.Y);
                    borders[frame.Key] = new Thickness(sliceGap * 0.5d, sliceGap * 0.5d, sliceGap * 0.5d, sliceGap * 0.5d);
                    inner[frame.Key] = CompoundVertexInnerLayoutType.Automatic;
                    foreach (Key member in members)
                        _ = compound.AddChildVertex(frame.Key, member);
                }

                CompoundFDPLayoutAlgorithm<Key, SEquatableEdge<Key>, CompoundGraph<Key, SEquatableEdge<Key>>> algo = new(
                    compound,
                    compoundSizes,
                    borders,
                    inner,
                    new CompoundFDPLayoutParameters { IdealEdgeLength = Math.Max(1d, layerGap + sliceGap) }) { Rand = new Random(0) };
                algo.Compute();
                return algo.VerticesPositions;
            });

        HashMap<Key, Vector2> corners = toHashMap(toSeq(raw).Choose(held => sizes.Find(held.Key).Map(size => {
            float x = float.IsFinite((float)held.Value.X) ? (float)held.Value.X : 0f;
            float y = float.IsFinite((float)held.Value.Y) ? (float)held.Value.Y : 0f;
            Vector2 corner = new Vector2(x, y) - size * 0.5f;
            return (held.Key, new Vector2(Directed(risingX, isHorizontal: true, corner.X, size.X), Directed(risingY, isHorizontal: false, corner.Y, size.Y)));
        })));

        float rankStride = flow.Of(cell) + layerGap;
        HashMap<Key, Vector2> ranked = corners.Map((key, at) => {
            Option<int> rank = options.Ranks.Find(key) || snapshot.FindNode(key).Bind(static node => node.Rank);
            return rank.Map(step => flow.With(at, step * rankStride * (direction is LayoutDirection.RightToLeft or LayoutDirection.BottomToTop ? -1f : 1f))).IfNone(at);
        });

        HashMap<Key, Vector2> pinnedApplied = ranked.AddOrUpdateRange(options.Pinned.AsIterable());

        if (options.RemoveOverlaps && options.Kind != GraphLayoutKind.Layered && pinnedApplied.Count > 1) {
            HashMap<Key, SKRect> boxes = toHashMap(pinnedApplied.AsIterable().Choose(pair => sizes.Find(pair.Key)
                .Map(size => (pair.Key, SKRect.Create(pair.Value.X, pair.Value.Y, size.X, size.Y)))));
            HashMap<Key, Vector2> separated = GraphBounds.RemoveOverlaps(boxes, sliceGap * 0.5f, sliceGap * 0.5f);
            HashSet<Key> locked = toHashSet(snapshot.Nodes.Filter(static node => node.Pinned).Map(static node => node.Key))
                .Union(options.Pinned.Keys);
            return separated.Map((key, pos) => locked.Contains(key) ? pinnedApplied.Find(key).IfNone(pos) : pos);
        }

        return pinnedApplied;
    }

    internal static Vector2 NodeSize(GraphNode node, Vector2 cell, PhysicalAxis flow)
        => node.Collapsed
            ? cell
            : node.Size.Filter(static size => Figure.Placeable(size) && size.X > 0f && size.Y > 0f)
                .IfNone(() => cell with { Y = cell.Y * (flow == PhysicalAxis.Horizontal ? 1 + int.Max(node.Inputs.Count, node.Outputs.Count) : 1) });

    private static bool Rising(PlotPlane plane, PhysicalAxis along) => plane.Dimension(along).Exists(static axis => axis.Domain.Span > 0f);

    private static float Directed(bool rising, bool isHorizontal, float start, float extent) => rising == isHorizontal ? start : -(start + extent);

    internal static LayoutSolveKey KeyOf(
        GraphSnapshot snapshot,
        Vector2 cell,
        PlotPlane plane,
        PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> explicitPositions,
        GraphLayoutOptions options)
        => new(
            snapshot.Nodes.Map(node => new NodeSolveKey(
                node.Key,
                NodeSize(node, cell, flow),
                node.Inputs.Map(static p => (p.Key, p.Side, p.Direction)),
                node.Outputs.Map(static p => (p.Key, p.Side, p.Direction)),
                node.Group,
                node.Collapsed,
                node.Rank,
                node.Pinned)).Strict(),
            snapshot.Wires.Map(static wire => new WireSolveKey(wire.Identity, wire.From, wire.To, wire.Relays, wire.Routing, wire.Clearance, wire.HitWidth)).Strict(),
            snapshot.Frames.Map(static frame => new FrameSolveKey(
                frame.Key,
                frame.Collapsed,
                frame is NodeFrame.Members members ? members.Nodes : [],
                frame is NodeFrame.Bounds bounds ? bounds.Frame.Standardized : SKRect.Empty)).Strict(),
            cell,
            flow,
            Rising(plane, PhysicalAxis.Horizontal),
            Rising(plane, PhysicalAxis.Vertical),
            explicitPositions,
            options);
}

public sealed class GraphLayoutSession : IDisposable {
    private readonly Lock _gate = new();
    private Option<SolvedGraphLayout> _current;
    private Option<LayoutSolveKey> _inflightKey;
    private CancellationTokenSource? _pending;
    private bool _disposed;

    public Option<SolvedGraphLayout> Current {
        get {
            lock (_gate)
                return _current;
        }
    }

    public SolvedGraphLayout Resolve(
        GraphSnapshot snapshot,
        Vector2 cell,
        PlotPlane plane,
        PhysicalAxis flow,
        Option<HashMap<Key, Vector2>> explicitPositions,
        GraphLayoutOptions options,
        Action? onSolved = null) {
        if (GraphLayoutSolver.TryGetCached(snapshot, cell, plane, flow, explicitPositions, options, out SolvedGraphLayout? hit) && hit is not null) {
            lock (_gate)
                _current = hit;
            return hit;
        }

        LayoutSolveKey requestedKey = GraphLayoutSolver.KeyOf(snapshot, cell, plane, flow, explicitPositions, options);
        Option<SolvedGraphLayout> retained;
        CancellationTokenSource? nextCts = null;
        lock (_gate) {
            retained = _current;
            if (!_disposed && retained.IsSome && _inflightKey != Some(requestedKey)) {
                _pending?.Cancel();
                _pending?.Dispose();
                nextCts = new CancellationTokenSource();
                _pending = nextCts;
                _inflightKey = requestedKey;
            }
        }

        return retained.Match(
            Some: held => {
                if (nextCts is not null) {
                    CancellationToken token = nextCts.Token;
                    _ = Task.Run(() => {
                        if (token.IsCancellationRequested)
                            return;
                        SolvedGraphLayout solved = GraphLayoutSolver.Solve(snapshot, cell, plane, flow, explicitPositions, options);
                        bool notify = false;
                        lock (_gate) {
                            if (!_disposed && !token.IsCancellationRequested) {
                                _current = solved;
                                _inflightKey = None;
                                notify = true;
                            }
                        }

                        if (notify)
                            onSolved?.Invoke();
                    }, token);
                }

                return held;
            },
            None: () => {
                SolvedGraphLayout immediate = GraphLayoutSolver.Solve(snapshot, cell, plane, flow, explicitPositions, options);
                lock (_gate)
                    _current = immediate;
                return immediate;
            });
    }

    public void Dispose() {
        CancellationTokenSource? toDispose;
        lock (_gate) {
            if (_disposed)
                return;
            _disposed = true;
            toDispose = _pending;
            _pending = null;
        }

        if (toDispose is not null) {
            toDispose.Cancel();
            toDispose.Dispose();
        }
    }
}

internal sealed record NodeSolveKey(
    Key Key,
    Vector2 Size,
    Seq<(Key Port, PortSide Side, Option<PortDirection> Direction)> Inputs,
    Seq<(Key Port, PortSide Side, Option<PortDirection> Direction)> Outputs,
    Option<Key> Group,
    bool Collapsed,
    Option<int> Rank,
    bool Pinned);

internal sealed record WireSolveKey(
    Key Identity,
    Socket From,
    Socket To,
    Seq<Vector2> Relays,
    Option<RouteMode> Routing,
    float Clearance,
    float HitWidth);

internal sealed record FrameSolveKey(
    Key Key,
    bool Collapsed,
    Seq<Key> Members,
    SKRect Bounds);

internal sealed record LayoutSolveKey(
    Seq<NodeSolveKey> Nodes,
    Seq<WireSolveKey> Wires,
    Seq<FrameSolveKey> Frames,
    Vector2 Cell,
    PhysicalAxis Flow,
    bool RisingX,
    bool RisingY,
    Option<HashMap<Key, Vector2>> ExplicitPositions,
    GraphLayoutOptions Options);
