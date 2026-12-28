using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using GraphShape.Algorithms.Layout;
using Microsoft.Msagl.Core;
using Microsoft.Msagl.Core.Geometry;
using Microsoft.Msagl.Core.Geometry.Curves;
using Microsoft.Msagl.Core.Layout;
using Microsoft.Msagl.Layout.MDS;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.Editing;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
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
    [Description("In layers, with the nodes of each frame together")]
    public static readonly GraphLayoutKind Compound = new();
}

[Description("How the nodes of a graph are placed and its wires run")]
public sealed record GraphLayout {
    public static GraphLayout Default { get; } = new();

    public GraphLayoutKind Kind { get; init; } = GraphLayoutKind.Layered;

    [Description("Width of a node and height of one of its rows, in units of the plane. Gaps and wires follow it unless stated")]
    public Vector2 Cell { get; init => field = new(Stated(value.X).IfNone(1f), Stated(value.Y).IfNone(1f)); } = new(160f, 24f);

    [Description("The axis wires run along. Inputs and outputs sit across it, on opposite sides of a node")]
    public PhysicalAxis Flow { get; init; } = PhysicalAxis.Horizontal;

    [Description("Which way layers follow one another. Unless stated, to the right or down with the flow")]
    public Option<LayoutDirection> Direction { get; init; }

    public Option<float> LayerGap { get; init; }

    [Description("Gap between neighbors in one layer")]
    public Option<float> NodeGap { get; init; }

    [Description("How often layers are ordered anew in search of fewer crossings")]
    public int CrossingRestarts { get; init; }

    public bool RemoveOverlaps { get; init; } = true;
    public RouteMode Routing { get; init; } = RouteMode.Cubic;

    [Description("How a wire runs through its waypoints, in place of a curve that leaves and enters at the ports")]
    public Option<Interpolation> Curve { get; init; }

    [Description("How far a wire keeps from nodes")]
    public Option<float> Clearance { get; init; }

    [Description("How wide a wire is to a pointer")]
    public Option<float> HitWidth { get; init; }

    internal LayoutDirection Heading => Direction.IfNone(() => Flow.Map(horizontal: LayoutDirection.LeftToRight, vertical: LayoutDirection.TopToBottom));

    internal bool Reverses
        => (Heading, Flow == PhysicalAxis.Horizontal) is (LayoutDirection.RightToLeft, true) or (LayoutDirection.BottomToTop, false);

    internal (float Clearance, float HitWidth) WireSize(Option<Wire> wire = default) {
        float extent = float.Min(Cell.X, Cell.Y);
        return ((wire.Bind(static held => held.Clearance).Bind(Stated) || Clearance.Bind(Stated)).IfNone(extent * 0.35f),
            (wire.Bind(static held => held.HitWidth).Bind(Stated) || HitWidth.Bind(Stated)).IfNone(extent * 0.25f));
    }

    private static Option<float> Stated(float value) => value is > 0f and < float.PositiveInfinity ? Some(value) : None;

    [Description("Places every node a person has not, and runs every wire. The plane says which way up and right are, down and right unless given")]
    public PlacedGraph Solve(Graph graph, Option<PlotPlane> plane = default, CancellationToken token = default) => new(graph, this, Facing(plane), token);

    internal static Vector2 Facing(Option<PlotPlane> plane)
        => plane.Map(static held => new Vector2(
            held.Dimension(PhysicalAxis.Horizontal).Exists(static axis => axis.Domain.Span < 0f) ? -1f : 1f,
            held.Dimension(PhysicalAxis.Vertical).Exists(static axis => axis.Domain.Span > 0f) ? -1f : 1f)).IfNone(Vector2.One);
}

[Description("Solves the layout of a changing graph beside the interface, which shows the last one until the next is ready")]
public sealed class GraphLayoutSession : IDisposable {
    private sealed record Request(Graph Graph, GraphLayout Layout, Vector2 Facing) {
        internal PlacedGraph Solved(CancellationToken token) => new(Graph, Layout, Facing, token);
    }

    private readonly Lock _gate = new();
    private readonly StateSource<long> _finished = StateSource.Held(0L);
    private Option<(Request Asked, PlacedGraph Shown)> _held;
    private Option<CancellationTokenSource> _work;
    private Option<Error> _failure;
    private Task _worker = Task.CompletedTask;
    private bool _disposed;

    [Description("Whether a layout is on its way, and why the last one failed. It changes when one arrives, which is the time to draw again")]
    public StateReading<(bool Solving, Option<Error> Failure)> State => new(IO.lift(() => { lock (_gate) return (_work.IsSome, _failure); }), _finished.Changed);

    public PlacedGraph Solve(GraphLayout layout, Graph graph, Option<PlotPlane> plane = default) {
        Request request = new(graph, layout, GraphLayout.Facing(plane));
        lock (_gate) {
            ObjectDisposedException.ThrowIf(_disposed, this);
            PlacedGraph shown = _held.Map(static held => held.Shown).IfNone(() => request.Solved(CancellationToken.None));
            if (_held.Exists(held => held.Asked != request)) {
                CancellationTokenSource source = new();
                _work.Iter(static work => work.Cancel());
                (_work, _failure) = (source, None);
                _worker = SolvedAsync(_worker, request, source);
            }

            _held = (request, shown);
            return shown;
        }
    }

    private async Task SolvedAsync(Task earlier, Request request, CancellationTokenSource source) {
        await earlier.ConfigureAwait(false);
        Fin<PlacedGraph> solved = await Task.Run(() => Try.lift(() => request.Solved(source.Token)).Run(), CancellationToken.None).ConfigureAwait(false);
        bool wanted;
        lock (_gate) {
            wanted = _work.Exists(work => ReferenceEquals(work, source));
            if (wanted) {
                (_work, _failure) = (None, solved.Match<Option<Error>>(Succ: static _ => None, Fail: static error => error));
                _held = solved.ToOption().Map(layout => (Asked: request, Shown: layout)) || _held;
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

internal sealed class NodePlacement {
    private sealed record Structure(
        Seq<(Key Key, Vector2 Size, Option<int> Rank)> Nodes, Seq<(Key From, Key To)> Links, Seq<Seq<Key>> Frames, GraphLayout Layout, Vector2 Facing);

    private static readonly ICache<Structure, HashMap<Key, Vector2>> s_solved = new ConcurrentLruBuilder<Structure, HashMap<Key, Vector2>>().WithCapacity(64).Build();

    private readonly Graph _graph;
    private readonly GraphLayout _layout;
    private readonly HashMap<Key, Vector2> _sizes;
    private readonly CancellationToken _token;
    private readonly PhysicalAxis _axis;
    private readonly float _heading;
    private readonly float _layerGap;
    private readonly float _nodeGap;

    private Vector2 Gap => _axis.With(new Vector2(_nodeGap), _layerGap);

    private NodePlacement(Graph graph, GraphLayout layout, HashMap<Key, Vector2> sizes, CancellationToken token) {
        (_graph, _layout, _sizes, _token) = (graph, layout, sizes, token);
        _axis = layout.Heading is LayoutDirection.LeftToRight or LayoutDirection.RightToLeft ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;
        _heading = layout.Heading is LayoutDirection.RightToLeft or LayoutDirection.BottomToTop ? -1f : 1f;
        _layerGap = layout.LayerGap.Filter(static gap => gap is >= 0f and < float.PositiveInfinity).IfNone(_axis.Of(layout.Cell));
        _nodeGap = layout.NodeGap.Filter(static gap => gap is >= 0f and < float.PositiveInfinity).IfNone(_axis.Cross.Of(layout.Cell));
    }

    // --- [POSITIONS]

    internal static HashMap<Key, Vector2> Positions(Graph graph, GraphLayout layout, Vector2 facing, HashMap<Key, Vector2> sizes, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        HashMap<Key, Vector2> placed = graph.Placed.Filter(Figure.Placeable);
        if (graph.Nodes.ForAll(node => placed.ContainsKey(node.Key)))
            return placed;

        NodePlacement placement = new(graph, layout, sizes, token);
        Structure structure = new(
            graph.Nodes.Map(node => (node.Key, placement.SizeOf(node.Key), node.Rank)).Strict(),
            toSeq(graph.Topology.Edges).Map(static edge => (edge.Source, edge.Target)).Strict(),
            layout.Kind == GraphLayoutKind.Compound ? graph.Frames.Map(static frame => frame.Nodes).Strict() : [], layout, facing);
        return placement.Around(s_solved.TryGet(structure, out HashMap<Key, Vector2> solved) ? solved : Kept(), placed);

        HashMap<Key, Vector2> Kept() {
            HashMap<Key, Vector2> made = placement.Solved(facing);
            token.ThrowIfCancellationRequested();
            s_solved.AddOrUpdate(structure, made);
            return made;
        }
    }

    private HashMap<Key, Vector2> Around(HashMap<Key, Vector2> solved, HashMap<Key, Vector2> placed) {
        bool tiered = _layout.Kind == GraphLayoutKind.Layered || _layout.Kind == GraphLayoutKind.Compound;
        HashMap<Key, Vector2> following = solved.Map((key, at) => placed.Find(key).IfNone(() => at + Drift(key)));
        if (!_layout.RemoveOverlaps || placed.IsEmpty)
            return following;

        SpatialIndex<Key> taken = SpatialIndex.Of(toSeq(placed.Keys).Map(key => (SKRect.Inflate(BoxOf(following, key), Gap.X, Gap.Y), key)));
        return GraphBounds.Separate(toSeq(_graph.Nodes.Map(static node => node.Key).OrderBy(key => taken.Overlaps(BoxOf(following, key))))
            .Map(key => (key, BoxOf(following, key), placed.ContainsKey(key), tiered ? Some(_axis.Cross) : None)).Strict(), Gap, _token);

        Vector2 Drift(Key key) {
            Seq<Key> neighbors = _graph.ConnectedTo(key).Map(wire => wire.From.Node == key ? wire.To.Node : wire.From.Node)
                .Filter(other => other != key && solved.ContainsKey(other)).Distinct().Strict();
            return neighbors.Count < 2 || !neighbors.ForAll(placed.ContainsKey) ? Vector2.Zero
                : neighbors.Fold(Vector2.Zero, (sum, other) => sum + placed[other] - solved[other]) / neighbors.Count;
        }
    }

    private HashMap<Key, Vector2> Solved(Vector2 facing) {
        IBidirectionalGraph<Key, SEquatableEdge<Key>> topology = _graph.Topology;
        HashMap<Key, int> ranks = _graph.Nodes.Choose(static node => node.Rank.Map(rank => (node.Key, Rank: rank)))
            .Fold(HashMap<Key, int>(), static (map, item) => map.TryAdd(item.Key, item.Rank));
        bool layered = _layout.Kind == GraphLayoutKind.Layered;
        (Seq<Seq<Key>> coupled, Seq<Seq<Key>> free) = (_layout.Kind == GraphLayoutKind.Circular || _layout.Kind == GraphLayoutKind.Compound
            ? [toSeq(topology.Vertices).Strict()] : _graph.Islands).Partition(island => island.Exists(ranks.ContainsKey));
        Seq<Key> constrained = coupled.Flatten().Strict();
        HashMap<Key, long> layers = layered && !constrained.IsEmpty ? Layers(constrained, ranks) : ranks.Map(static rank => (long)rank);
        HashMap<long, (int Index, float Center)> bands = toSeq(layers.AsIterable().GroupBy(static pair => pair.Value, pair => _axis.Of(SizeOf(pair.Key))).OrderBy(static row => row.Key))
            .Fold((Bands: HashMap<long, (int Index, float Center)>(), Next: 0L, End: 0f), (state, row) => {
                float extent = row.Max();
                float start = state.End + (state.Bands.IsEmpty ? 0L : row.Key - state.Next) * (_axis.Of(_layout.Cell) + _layerGap);
                return (state.Bands.Add(row.Key, (state.Bands.Count, start + extent * 0.5f)), row.Key + 1L, start + extent + _layerGap);
            }).Bands;

        HashMap<Key, Vector2> packed = Packed((constrained.IsEmpty ? free : [constrained, .. free]).Map(Arranged).Strict());
        HashMap<Key, Vector2> apart = _layout.RemoveOverlaps && !(ranks.IsEmpty && (layered || _layout.Kind == GraphLayoutKind.Force))
            ? GraphBounds.Separate(_graph.Nodes.Map(node => (
                node.Key, BoxOf(packed, node.Key), Fixed: false, layers.ContainsKey(node.Key) ? Some(_axis.Cross) : None)).Strict(), Gap, _token)
            : packed;
        HashMap<Key, Vector2> faced = apart.Map((key, corner) => {
            Vector2 half = SizeOf(key) * 0.5f;
            return (corner + half) * facing - half;
        });
        Vector2 origin = Extent(faced).Location;
        return faced.Map(at => at - origin);

        Option<(int Index, float Center)> BandOf(Key key) => layers.Find(key).Bind(bands.Find);

        HashMap<Key, Vector2> Arranged(Seq<Key> island) {
            HashMap<Key, Vector2> held = island.Count is 1 ? HashMap((island[0], Vector2.Zero))
                : _layout.Kind.Switch(island, layered: Tiered, tree: Tree, circular: Circular, force: Force, compound: Tiered);
            HashMap<Key, Vector2> rows = toHashMap(island.Choose(key =>
                from at in held.Find(key)
                from band in BandOf(key)
                select (key, _axis.With(at, _heading * band.Center - _axis.Of(SizeOf(key)) * 0.5f))));
            Vector2 shift = toSeq(rows.AsIterable()).Fold(Vector2.Zero, (sum, row) => sum + held[row.Key] - row.Value) / int.Max(1, rows.Count);
            return held.Map((key, at) => rows.Find(key).Map(row => row + shift).IfNone(at));
        }

        HashMap<Key, Vector2> Tiered(Seq<Key> nodes) => Layered(nodes, key => BandOf(key).Filter(_ => layered).Map(static band => band.Index));
    }

    // --- [LAYERS]

    private HashMap<Key, long> Layers(Seq<Key> nodes, HashMap<Key, int> ranks) {
        Seq<(int Rank, Key Key)> rails = toSeq(nodes.Choose(key => ranks.Find(key).Map(rank => (Rank: rank, Key: key)))
            .AsEnumerable().DistinctBy(static rail => rail.Rank).OrderBy(static rail => rail.Rank)).Strict();
        HashMap<int, Key> heads = toHashMap(rails);
        Key HeadOf(Key key) => ranks.Find(key).Bind(heads.Find).IfNone(key);

        BidirectionalGraph<Key, SEquatableTaggedEdge<Key, long>> order = new(allowParallelEdges: false);
        _ = order.AddVertexRange(nodes.Map(HeadOf));
        _ = order.AddEdgeRange(rails.Zip(rails.Tail).Map(static pair =>
            new SEquatableTaggedEdge<Key, long>(pair.First.Key, pair.Second.Key, (long)pair.Second.Rank - pair.First.Rank)));
        foreach (SEquatableEdge<Key> edge in nodes.Bind(key => toSeq(_graph.Topology.OutEdges(key)))) {
            (Key from, Key to) = (HeadOf(edge.Source), HeadOf(edge.Target));
            if (from != to)
                _ = order.AddEdge(order.ShortestPath(to, from, cancellationToken: _token).IsSome ? new(to, from, 1L) : new(from, to, 1L));
        }

        HashMap<Key, long> earliest = toSeq(order.TopologicalSort()).Fold(HashMap<Key, long>(), (known, key) => known.Add(key,
            order.InEdges(key).Aggregate(0L, (latest, edge) => long.Max(latest, known.Find(edge.Source).IfNone(0L) + edge.Tag))));
        return toHashMap(nodes.Map(key => {
            Key head = HeadOf(key);
            return (key, order.IsInEdgesEmpty(head) && !order.IsOutEdgesEmpty(head)
                ? order.OutEdges(head).Min(edge => earliest.Find(edge.Target).IfNone(0L) - edge.Tag)
                : earliest.Find(head).IfNone(0L));
        }));
    }

    private HashMap<Key, Vector2> Layered(Seq<Key> nodes, Func<Key, Option<int>> layer) {
        const float PackageCell = 32f;
        float unit = PackageCell / float.Min(_layout.Cell.X, _layout.Cell.Y);
        bool compound = _layout.Kind == GraphLayoutKind.Compound;
        HashMap<Key, string> names = toHashMap(nodes.Map(static (key, index) => (key, index.ToString(CultureInfo.InvariantCulture))));
        HashMap<Key, int> owners = compound ? _graph.Frames.Map(static (frame, index) => (frame.Nodes, Index: index))
            .Bind(static frame => frame.Nodes.Map(member => (Member: member, frame.Index)))
            .Fold(HashMap<Key, int>(), static (map, pair) => map.TryAdd(pair.Member, pair.Index)) : [];
        Sugiyama.LayoutGraph graph = new(
            _axis.Map(horizontal: _heading > 0f ? Sugiyama.LayoutDirection.LR : Sugiyama.LayoutDirection.RL,
                vertical: _heading > 0f ? Sugiyama.LayoutDirection.TD : Sugiyama.LayoutDirection.BT),
            [.. nodes.Map(key => new Sugiyama.LayoutNode(names[key], SizeOf(key).X * unit, SizeOf(key).Y * unit))],
            [.. from edge in nodes.Bind(key => toSeq(_graph.Topology.OutEdges(key)))
                let span = (from tail in layer(edge.Source) from head in layer(edge.Target) select head - tail).IfNone(1)
                where edge.Source != edge.Target && span is not 0
                select span > 0
                    ? new Sugiyama.LayoutEdge(names[edge.Source], names[edge.Target], MinLength: span)
                    : new Sugiyama.LayoutEdge(names[edge.Target], names[edge.Source], MinLength: -span)],
            [.. nodes.Choose(key => owners.Find(key).Map(owner => (Owner: owner, Name: names[key]))).GroupBy(static item => item.Owner, static item => item.Name)
                .Select(static frame => new Sugiyama.LayoutSubgraph(frame.Key.ToString(CultureInfo.InvariantCulture), "", [.. frame], []))]);
        Sugiyama.LayoutOptions options = new() {
            Padding = 0d,
            NodeSpacing = _nodeGap * unit,
            LayerSpacing = _layerGap * unit,
            ComponentSpacing = _nodeGap * unit,
            SeparateComponents = false,
            BalancedPlacement = true,
            UseModelOrderForRealNodes = true,
            CrossingRestarts = int.Max(0, _layout.CrossingRestarts),
            GroupPadding = _layout.Cell.Y * unit,
            GroupHeaderHeight = 0d,
            CancellationToken = _token,
        };
        return toHashMap(toSeq((compound ? Sugiyama.HierarchicalLayout.Compute(graph, options) : Sugiyama.SugiyamaLayout.Compute(graph, options)).Nodes).Map(node => (
            nodes[int.Parse(node.Id, CultureInfo.InvariantCulture)], new Vector2((float)(node.X / unit), (float)(node.Y / unit)))));
    }

    // --- [SHAPES]

    private HashMap<Key, Vector2> Tree(Seq<Key> nodes)
        => Centered(nodes, (graph, sizes) => new SimpleTreeLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>(
            graph, sizes, new SimpleTreeLayoutParameters {
                Direction = _layout.Heading,
                LayerGap = _layerGap,
                VertexGap = _nodeGap,
                SpanningTreeGeneration = SpanningTreeGeneration.BFS,
            }) { Rand = new Random(0) });

    private HashMap<Key, Vector2> Circular(Seq<Key> nodes)
        => Centered(nodes, static (graph, sizes) => new CircularLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>(
            graph, sizes, new CircularLayoutParameters()) { Rand = new Random(0) });

    private HashMap<Key, Vector2> Centered(Seq<Key> nodes, Func<BidirectionalGraph<Key, SEquatableEdge<Key>>, System.Collections.Generic.Dictionary<Key, GraphShape.Size>,
        ILayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>> build) {
        ILayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>> algorithm = build(
            nodes.ToBidirectionalGraph(key => _graph.Topology.OutEdges(key).Where(static edge => edge.Source != edge.Target), allowParallelEdges: false),
            nodes.ToDictionary(static key => key, key => new GraphShape.Size(SizeOf(key).X, SizeOf(key).Y)));
        _token.ThrowIfCancellationRequested();
        using CancellationTokenRegistration registration = _token.Register(algorithm.Abort);
        algorithm.Started += (_, _) => {
            if (_token.IsCancellationRequested)
                algorithm.Abort();
        };
        algorithm.Compute();
        _token.ThrowIfCancellationRequested();
        return toHashMap(nodes.Map(key => {
            Vector2 center = algorithm.VerticesPositions.TryGetValue(key, out GraphShape.Point point) ? new Vector2((float)point.X, (float)point.Y) : Vector2.Zero;
            return (key, (Figure.Placeable(center) ? center : Vector2.Zero) - SizeOf(key) * 0.5f);
        }));
    }

    private HashMap<Key, Vector2> Force(Seq<Key> nodes) {
        double scale = Math.ScaleB(1d, 10 - Math.ILogB(float.Min(_layout.Cell.X, _layout.Cell.Y)));
        double reach = (_layerGap + Math.Sqrt(nodes.Sum(key => (double)SizeOf(key).X * SizeOf(key).Y) / nodes.Count)) * scale;
        HashMap<Key, Node> drawn = toHashMap(nodes.Map(key => (key, new Node(CurveFactory.CreateRectangle(SizeOf(key).X * scale, SizeOf(key).Y * scale, default)))));
        GeometryGraph graph = new();
        nodes.Iter(key => graph.Nodes.Add(drawn[key]));
        nodes.Bind(key => toSeq(_graph.Topology.OutEdges(key))).Filter(static edge => edge.Source != edge.Target)
            .Iter(edge => graph.Edges.Add(new Edge(drawn[edge.Source], drawn[edge.Target])));
        new MdsGraphLayout(new MdsLayoutSettings {
            NodeSeparation = _nodeGap * scale,
            RemoveOverlaps = _layout.RemoveOverlaps,
            RunInParallel = false,
            ScaleX = reach,
            ScaleY = reach,
        }, graph).Complete(_token);
        return drawn.Map((key, node) => new Vector2((float)(node.Center.X / scale), (float)(node.Center.Y / scale)) - SizeOf(key) * 0.5f);
    }

    // --- [ISLANDS]

    private HashMap<Key, Vector2> Packed(Seq<HashMap<Key, Vector2>> islands) {
        if (islands is [var only])
            return only;

        Seq<RectangleToPack<(HashMap<Key, Vector2> Nodes, Vector2 Corner)>> pieces = islands.Map(island => {
            SKRect box = Extent(island);
            Vector2 room = new Vector2(box.Width, box.Height) + Gap;
            return new RectangleToPack<(HashMap<Key, Vector2> Nodes, Vector2 Corner)>(new Rectangle(0d, 0d, room.X, room.Y), (island, box.Location));
        }).Strict();
        new OptimalRectanglePacking<(HashMap<Key, Vector2> Nodes, Vector2 Corner)>(pieces, PackingConstants.GoldenRatio).Complete(_token);
        return pieces.Fold(HashMap<Key, Vector2>(), static (placed, piece) => {
            Vector2 offset = new Vector2((float)piece.Rectangle.Left, (float)piece.Rectangle.Bottom) - piece.Data.Corner;
            return placed.TryAddRange(piece.Data.Nodes.Map(at => at + offset).AsIterable());
        });
    }

    private Vector2 SizeOf(Key key) => _sizes.Find(key).IfNone(_layout.Cell);

    private SKRect BoxOf(HashMap<Key, Vector2> corners, Key key) => SKRect.Create(corners.Find(key).IfNone(Vector2.Zero), new SKSize(SizeOf(key)));

    private SKRect Extent(HashMap<Key, Vector2> corners) => GraphBounds.Enclosing(toSeq(corners.Keys).Map(key => BoxOf(corners, key))).IfNone(SKRect.Empty);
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
