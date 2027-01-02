using System.Globalization;
using System.Numerics;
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
    public static readonly GraphLayoutKind Compound = new();
}

public sealed record GraphLayout {
    public GraphLayoutKind Kind { get; init; } = GraphLayoutKind.Layered;
    public Vector2 Cell { get; init => field = new(Stated(value.X).IfNone(1f), Stated(value.Y).IfNone(1f)); } = new(160f, 24f);
    public PhysicalAxis Flow { get; init; } = PhysicalAxis.Horizontal;
    public Option<LayoutDirection> Direction { get; init; }
    public Option<float> LayerGap { get; init; }
    public Option<float> NodeGap { get; init; }
    public Option<Sugiyama.LayoutOptions> Layering { get; init; }
    public SpanningTreeGeneration SpanningTree { get; init; } = SpanningTreeGeneration.BFS;
    public double PackingRatio { get; init => field = value is > 0d and < double.PositiveInfinity ? value : PackingConstants.GoldenRatio; } = PackingConstants.GoldenRatio;
    public bool RemoveOverlaps { get; init; } = true;

    public RouteMode Routing { get; init; } = RouteMode.Cubic;
    public Option<Interpolation> Curve { get; init; }
    public Option<float> Clearance { get; init; }
    public Option<float> HitWidth { get; init; }
    public Option<float> EdgeSeparation { get; init; }

    internal LayoutDirection Heading => Direction.IfNone(() => Flow.Map(horizontal: LayoutDirection.LeftToRight, vertical: LayoutDirection.TopToBottom));

    internal bool Reverses
        => (Heading, Flow == PhysicalAxis.Horizontal) is (LayoutDirection.RightToLeft, true) or (LayoutDirection.BottomToTop, false);

    public PlacedGraph Solve(Graph graph, Option<PlotPlane> plane = default, CancellationToken token = default) => new(graph, this, Facing(plane), None, token);

    internal float Spacing => EdgeSeparation.Bind(Stated).IfNone(float.Min(Cell.X, Cell.Y) * 0.25f);

    internal (float Clearance, float HitWidth) WireSize(Option<Wire> wire) {
        float extent = float.Min(Cell.X, Cell.Y);
        return ((wire.Bind(static held => held.Clearance).Bind(Stated) || Clearance.Bind(Stated)).IfNone(extent * 0.35f),
            (wire.Bind(static held => held.HitWidth).Bind(Stated) || HitWidth.Bind(Stated)).IfNone(extent * 0.25f));
    }

    internal static Vector2 Facing(Option<PlotPlane> plane)
        => plane.Map(static held => new Vector2(
            held.Dimension(PhysicalAxis.Horizontal).Exists(static axis => axis.Domain.Span < 0f) ? -1f : 1f,
            held.Dimension(PhysicalAxis.Vertical).Exists(static axis => axis.Domain.Span > 0f) ? -1f : 1f)).IfNone(Vector2.One);

    private static Option<float> Stated(float value) => value is > 0f and < float.PositiveInfinity ? Some(value) : None;
}

public sealed class GraphLayoutSession : IDisposable {
    private readonly Lock _gate = new();
    private readonly Broadcast<Unit> _finished = new(replay: true);
    private Option<((Graph Graph, GraphLayout Layout, Vector2 Facing) Asked, Lazy<PlacedGraph> Shown)> _held;
    private Option<CancellationTokenSource> _work;
    private Option<(Error Reason, IO<Unit> Retry)> _failure;
    private bool _disposed;

    public StateReading<(bool Solving, Option<Error> Failure)> State
        => new(IO.lift(() => { lock (_gate) return (_work.IsSome, _failure.Map(static held => held.Reason)); }), _finished.Source);

    public (PlacedGraph Placed, Option<(Error Reason, IO<Unit> Retry)> Failure) Solve(GraphLayout layout, Graph graph, Option<PlotPlane> plane = default) {
        (Graph Graph, GraphLayout Layout, Vector2 Facing) asked = (graph, layout, GraphLayout.Facing(plane));
        Lazy<PlacedGraph> shown;
        Option<(Error Reason, IO<Unit> Retry)> failure;
        lock (_gate) {
            ObjectDisposedException.ThrowIf(_disposed, this);
            shown = _held.Filter(held => held.Asked == asked).Map(static held => held.Shown).IfNone(() => {
                HashMap<Key, Vector2> prior = _held.Filter(static held => held.Shown.IsValueCreated).Map(static held => held.Shown.Value.Positions).IfNone([]);
                Lazy<PlacedGraph> preview = new(() => new PlacedGraph(graph, layout, asked.Facing, Some(prior), CancellationToken.None));
                _held = (asked, preview);
                Start(asked);
                return preview;
            });
            failure = _failure;
        }

        return (shown.Value, failure);
    }

    private void Start((Graph Graph, GraphLayout Layout, Vector2 Facing) asked) {
        _failure = None;
        _work.Match(Some: static active => active.Cancel(), None: () => {
            CancellationTokenSource source = new();
            _work = source;
            _ = Task.Run(() => Solve(asked, source), CancellationToken.None);
        });
    }

    private void Solve((Graph Graph, GraphLayout Layout, Vector2 Facing) asked, CancellationTokenSource source) {
        using (source) {
            Fin<PlacedGraph> solved = Try.lift(() => new PlacedGraph(asked.Graph, asked.Layout, asked.Facing, None, source.Token)).Run();
            lock (_gate) {
                _work = None;
                if (source.IsCancellationRequested) {
                    _held.Iter(next => Start(next.Asked));
                    return;
                }

                _failure = solved.FailSpan() is [var error] ? Some((Reason: error, Retry: IO.lift(() => {
                    lock (_gate) {
                        ObjectDisposedException.ThrowIf(_disposed, this);
                        _held.Filter(_ => _failure.Exists(held => ReferenceEquals(held.Reason, error))).Iter(next => Start(next.Asked));
                    }
                }))) : None;
                solved.ToOption().Iter(layout => _held = (asked, new Lazy<PlacedGraph>(layout)));
            }
        }

        _ = _finished.Publish(unit).RunSafe();
    }

    public void Dispose() {
        lock (_gate) {
            _disposed = true;
            _work.Iter(static work => work.Cancel());
            (_work, _held, _failure) = (None, None, None);
            _finished.Complete();
        }
    }
}

internal sealed class NodePlacement(Graph graph, GraphLayout layout, HashMap<Key, Vector2> sizes, CancellationToken token) {
    private sealed record Structure(
        Seq<(Key Key, Vector2 Size, Option<int> Rank)> Nodes, Seq<(Key From, Key To)> Links, Seq<Seq<Key>> Frames, GraphLayout Layout, Vector2 Facing);

    private static readonly FastConcurrentLru<Structure, HashMap<Key, Vector2>> s_solved = new(64);

    private readonly float _heading = layout.Heading is LayoutDirection.RightToLeft or LayoutDirection.BottomToTop ? -1f : 1f;

    private PhysicalAxis Axis { get; } = layout.Heading is LayoutDirection.LeftToRight or LayoutDirection.RightToLeft ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;
    private Option<Sugiyama.LayoutOptions> Layering { get; } = layout.Kind == GraphLayoutKind.Layered || layout.Kind == GraphLayoutKind.Compound ? layout.Layering : None;

    private float LayerGap => (layout.LayerGap || Layering.Map(static options => (float)options.LayerSpacing))
        .Filter(static gap => gap is >= 0f and < float.PositiveInfinity).IfNone(Axis.Of(layout.Cell));

    private float NodeGap => (layout.NodeGap || Layering.Map(static options => (float)options.NodeSpacing))
        .Filter(static gap => gap is >= 0f and < float.PositiveInfinity).IfNone(Axis.Cross.Of(layout.Cell));

    private Vector2 Gap => Axis.With(new Vector2(NodeGap), LayerGap);

    internal static void Run(AlgorithmBase algorithm, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        CancelToken cancel = new();
        using CancellationTokenRegistration registration = token.Register(() => cancel.Canceled = true);
        algorithm.Run(cancel);
        token.ThrowIfCancellationRequested();
    }

    private Seq<SEquatableEdge<Key>> Outgoing(Key key) => toSeq(graph.Topology.OutEdges(key)).Filter(static edge => edge.Source != edge.Target);
    private Vector2 SizeOf(Key key) => sizes.Find(key).IfNone(layout.Cell);
    private SKRect BoxOf(HashMap<Key, Vector2> corners, Key key) => SKRect.Create(corners.Find(key).IfNone(Vector2.Zero), new SKSize(SizeOf(key)));
    private SKRect Extent(HashMap<Key, Vector2> corners) => GraphBounds.Enclosing(toSeq(corners.Keys).Map(key => BoxOf(corners, key))).IfNone(SKRect.Empty);

    // --- [POSITIONS]

    internal HashMap<Key, Vector2> Positions(Vector2 facing, Option<HashMap<Key, Vector2>> previous) {
        token.ThrowIfCancellationRequested();
        HashMap<Key, Vector2> placed = graph.Placed.Filter((key, at) => sizes.ContainsKey(key) && Figure.Placeable(at));
        if (placed.Count == sizes.Count)
            return placed;

        if (previous.IsSome) {
            HashMap<Key, Vector2> known = placed.TryAddRange(previous.IfNone([]).Filter((key, _) => sizes.ContainsKey(key)).AsIterable());
            float start = known.IsEmpty ? 0f : Extent(known).Bottom + Gap.Y;
            return known.TryAddRange(graph.Nodes.Filter(node => !known.ContainsKey(node.Key)).Offsets(start,
                (cursor, node) => cursor + SizeOf(node.Key).Y + Gap.Y, static (node, y) => (node.Key, new Vector2(0f, y))));
        }

        Structure structure = new(
            graph.Nodes.Map(node => (node.Key, SizeOf(node.Key), node.Rank)).Strict(),
            toSeq(graph.Topology.Edges).Map(static edge => (edge.Source, edge.Target)).Strict(),
            layout.Kind == GraphLayoutKind.Compound ? graph.Frames.Map(static frame => frame.Nodes).Strict() : [], layout, facing);
        HashMap<Key, Vector2> positions = s_solved.GetOrAdd(structure, static (key, owner) => owner.Solved(key.Facing), this);
        token.ThrowIfCancellationRequested();
        return placed.IsEmpty ? positions : Around(positions, placed);
    }

    private HashMap<Key, Vector2> Around(HashMap<Key, Vector2> solved, HashMap<Key, Vector2> placed) {
        HashMap<Key, Vector2> following = solved.Map((key, at) => placed.Find(key).IfNone(() => placed.Count < 2 ? at : at + Drift(key)));
        if (!layout.RemoveOverlaps)
            return following;

        SpatialIndex<Key> taken = SpatialIndex.Of(toSeq(placed.Keys).Map(key => (SKRect.Inflate(BoxOf(following, key), Gap.X, Gap.Y), key)));
        Option<PhysicalAxis> travel = layout.Kind == GraphLayoutKind.Layered || layout.Kind == GraphLayoutKind.Compound ? Some(Axis.Cross) : None;
        return GraphBounds.Separate(toSeq(graph.Nodes.Map(node => (node.Key, Box: BoxOf(following, node.Key), placed.ContainsKey(node.Key), travel))
            .OrderBy(item => taken.Overlaps(item.Box))), Gap, token);

        Vector2 Drift(Key key)
            => graph.ConnectedTo(key).Map(wire => wire.From.Node == key ? wire.To.Node : wire.From.Node)
                .Filter(other => other != key).Distinct().Choose(other => solved.Find(other).Map(at => (Key: other, At: at)))
                .FoldM((Sum: Vector2.Zero, Count: 0), (state, other) => placed.Find(other.Key)
                    .Map(at => (Sum: state.Sum + (at - other.At), Count: state.Count + 1))).As()
                .Filter(static drift => drift.Count >= 2).Map(static drift => drift.Sum / drift.Count).IfNone(Vector2.Zero);
    }

    private HashMap<Key, Vector2> Solved(Vector2 facing) {
        IBidirectionalGraph<Key, SEquatableEdge<Key>> topology = graph.Topology;
        HashMap<Key, int> ranks = toHashMap(graph.Nodes.Choose(static node => node.Rank.Map(rank => (node.Key, rank))));
        bool layered = layout.Kind == GraphLayoutKind.Layered;
        (Seq<Seq<Key>> coupled, Seq<Seq<Key>> free) = (layout.Kind == GraphLayoutKind.Circular || layout.Kind == GraphLayoutKind.Compound
            ? [toSeq(topology.Vertices).Strict()] : graph.Islands(token)).Partition(island => island.Exists(ranks.ContainsKey));
        Seq<Key> constrained = coupled.Flatten().Strict();
        HashMap<Key, long> layers = layered && !constrained.IsEmpty ? Layers(constrained, ranks) : ranks.Map(static rank => (long)rank);
        HashMap<long, (int Index, float Center)> bands = toSeq(layers.AsIterable().GroupBy(static pair => pair.Value, pair => Axis.Of(SizeOf(pair.Key))).OrderBy(static row => row.Key))
            .Fold((Bands: HashMap<long, (int Index, float Center)>(), Next: 0L, End: 0f), (state, row) => {
                float extent = row.Max();
                float start = state.End + (state.Bands.IsEmpty ? 0L : row.Key - state.Next) * (Axis.Of(layout.Cell) + LayerGap);
                return (state.Bands.Add(row.Key, (state.Bands.Count, start + extent * 0.5f)), row.Key + 1L, start + extent + LayerGap);
            }).Bands;

        HashMap<Key, Vector2> packed = Packed((constrained.IsEmpty ? free : [constrained, .. free]).Map(Arranged).Strict());
        HashMap<Key, Vector2> apart = layout.RemoveOverlaps && !(ranks.IsEmpty && (layered || layout.Kind == GraphLayoutKind.Force))
            ? GraphBounds.Separate(graph.Nodes.Map(node => (
                node.Key, BoxOf(packed, node.Key), Fixed: false, layers.ContainsKey(node.Key) ? Some(Axis.Cross) : None)).Strict(), Gap, token)
            : packed;
        HashMap<Key, Vector2> faced = facing == Vector2.One ? apart : apart.Map((key, corner) => corner * facing + SizeOf(key) * ((facing - Vector2.One) * 0.5f));
        Vector2 origin = Extent(faced).Location;
        token.ThrowIfCancellationRequested();
        return origin == Vector2.Zero ? faced : faced.Map(at => at - origin);

        Option<(int Index, float Center)> BandOf(Key key) => layers.Find(key).Bind(bands.Find);

        HashMap<Key, Vector2> Arranged(Seq<Key> island) {
            HashMap<Key, Vector2> held = island.Count is 1 ? HashMap((island[0], Vector2.Zero))
                : layout.Kind.Switch(island, layered: Tiered, tree: Centered, circular: Centered, force: Force, compound: Tiered);
            HashMap<Key, Vector2> rows = toHashMap(island.Choose(key =>
                from at in held.Find(key)
                from band in BandOf(key)
                select (key, Axis.With(at, _heading * band.Center - Axis.Of(SizeOf(key)) * 0.5f))));
            if (rows.IsEmpty) return held;
            Vector2 shift = toSeq(rows.AsIterable()).Fold(Vector2.Zero, (sum, row) => sum + held[row.Key] - row.Value) / rows.Count;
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
        foreach ((Key from, Key to) in nodes.Bind(Outgoing)
            .Map(edge => (From: HeadOf(edge.Source), To: HeadOf(edge.Target))).Filter(static edge => edge.From != edge.To).Distinct())
            _ = order.AddEdge(!order.IsOutEdgesEmpty(to) && !order.IsInEdgesEmpty(from) && order.ShortestPath(to, from, cancellationToken: token).IsSome
                ? new(to, from, 1L) : new(from, to, 1L));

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
        bool compound = layout.Kind == GraphLayoutKind.Compound;
        HashMap<Key, string> names = toHashMap(nodes.Map(static (key, index) => (key, index.ToString(CultureInfo.InvariantCulture))));
        HashMap<Key, int> owners = compound ? toHashMap(graph.Frames.Map(static (frame, index) => frame.Nodes.Map(member => (member, index))).Flatten()) : [];
        Sugiyama.LayoutGraph drawing = new(
            Axis.Map(horizontal: _heading > 0f ? Sugiyama.LayoutDirection.LR : Sugiyama.LayoutDirection.RL,
                vertical: _heading > 0f ? Sugiyama.LayoutDirection.TD : Sugiyama.LayoutDirection.BT),
            [.. from key in nodes let size = SizeOf(key) select new Sugiyama.LayoutNode(names[key], size.X, size.Y)],
            [.. from edge in nodes.Bind(Outgoing)
                let span = (from tail in layer(edge.Source) from head in layer(edge.Target) select head - tail).IfNone(1)
                where span is not 0
                select span > 0
                    ? new Sugiyama.LayoutEdge(names[edge.Source], names[edge.Target], MinLength: span)
                    : new Sugiyama.LayoutEdge(names[edge.Target], names[edge.Source], MinLength: -span)],
            [.. nodes.Choose(key => owners.Find(key).Map(owner => (Owner: owner, Name: names[key]))).GroupBy(static item => item.Owner, static item => item.Name)
                .Select(static frame => new Sugiyama.LayoutSubgraph(frame.Key.ToString(CultureInfo.InvariantCulture), "", [.. frame], []))]);
        Sugiyama.LayoutOptions options = Layering.IfNone(() => new Sugiyama.LayoutOptions {
            Padding = 0d,
            ComponentSpacing = NodeGap,
            SeparateComponents = false,
            BalancedPlacement = true,
            UseModelOrderForRealNodes = true,
            GroupPadding = layout.Cell.Y,
            GroupHeaderHeight = 0d,
        }) with { NodeSpacing = NodeGap, LayerSpacing = LayerGap, CancellationToken = token };
        return toHashMap(toSeq((compound ? Sugiyama.HierarchicalLayout.Compute(drawing, options) : Sugiyama.SugiyamaLayout.Compute(drawing, options)).Nodes).Map(node => (
            nodes[int.Parse(node.Id, CultureInfo.InvariantCulture)], new Vector2((float)node.X, (float)node.Y))));
    }

    // --- [SHAPES]

    private HashMap<Key, Vector2> Centered(Seq<Key> nodes) {
        BidirectionalGraph<Key, SEquatableEdge<Key>> drawing = nodes.ToBidirectionalGraph(key => Outgoing(key).AsEnumerable(), allowParallelEdges: false);
        System.Collections.Generic.Dictionary<Key, GraphShape.Size> extents = nodes.ToDictionary(static key => key, key => {
            Vector2 size = SizeOf(key);
            return new GraphShape.Size(size.X, size.Y);
        });
        ILayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>> algorithm = layout.Kind == GraphLayoutKind.Tree
            ? new SimpleTreeLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>(drawing, extents, new SimpleTreeLayoutParameters {
                Direction = layout.Heading, LayerGap = LayerGap, VertexGap = NodeGap, SpanningTreeGeneration = layout.SpanningTree,
            }) { Rand = new Random(0) }
            : new CircularLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>(drawing, extents, new CircularLayoutParameters()) { Rand = new Random(0) };
        token.ThrowIfCancellationRequested();
        using CancellationTokenRegistration cancellation = token.Register(algorithm.Abort);
        algorithm.Compute();
        token.ThrowIfCancellationRequested();
        return toHashMap(nodes.Map(key => {
            Vector2 center = algorithm.VerticesPositions.TryGetValue(key, out GraphShape.Point point) ? new Vector2((float)point.X, (float)point.Y) : Vector2.Zero;
            return (key, (Figure.Placeable(center) ? center : Vector2.Zero) - SizeOf(key) * 0.5f);
        }));
    }

    private HashMap<Key, Vector2> Force(Seq<Key> nodes) {
        double scale = Math.ScaleB(1d, 10 - Math.ILogB(float.Min(layout.Cell.X, layout.Cell.Y)));
        double reach = (LayerGap + Math.Sqrt(nodes.Map(SizeOf).Sum(static size => (double)size.X * size.Y) / nodes.Count)) * scale;
        HashMap<Key, Node> drawn = toHashMap(from key in nodes let size = SizeOf(key)
                                             select (key, new Node(CurveFactory.CreateRectangle(size.X * scale, size.Y * scale, default))));
        GeometryGraph drawing = new();
        nodes.Iter(key => drawing.Nodes.Add(drawn[key]));
        nodes.Bind(Outgoing).Iter(edge => drawing.Edges.Add(new Edge(drawn[edge.Source], drawn[edge.Target])));
        Run(new MdsGraphLayout(new MdsLayoutSettings {
            NodeSeparation = NodeGap * scale,
            RemoveOverlaps = layout.RemoveOverlaps,
            RunInParallel = false,
            ScaleX = reach,
            ScaleY = reach,
        }, drawing), token);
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
        Run(new OptimalRectanglePacking<(HashMap<Key, Vector2> Nodes, Vector2 Corner)>(pieces, layout.PackingRatio), token);
        return pieces.Fold(HashMap<Key, Vector2>(), static (placed, piece) => {
            Vector2 offset = new Vector2((float)piece.Rectangle.Left, (float)piece.Rectangle.Bottom) - piece.Data.Corner;
            return placed.TryAddRange(piece.Data.Nodes.Map(at => at + offset).AsIterable());
        });
    }
}
