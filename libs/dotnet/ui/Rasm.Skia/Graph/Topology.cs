using System.Numerics;
using System.Runtime.CompilerServices;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.Graph;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Port(Key Key, DataSeries Type) {
    public Option<string> Name { get; init; }
    public Option<PortDirection> Direction { get; init; }
    public PortCardinality Cardinality { get; init; } = new PortCardinality.Single();
    public PortSide Side { get; init; } = PortSide.Auto;
    public WireDataStyle DataStyle { get; init; } = WireDataStyle.Item;
}

public sealed record Socket(Key Node, Key Port);

public sealed record Wire(Socket From, Socket To) {
    public Option<Key> Id { get; init; }
    public Seq<Vector2> Relays { get; init; }
    public Option<string> Label { get; init; }
    public Option<RouteMode> Routing { get; init; }
    public WireDataStyle DataStyle { get; init; } = WireDataStyle.Item;
    public float HitWidth { get; init; }
    public float Clearance { get; init; }

    public Key Identity => Id.IfNone(() => Key.Composed(From.Node, From.Port, To.Node, To.Port));
}

public closed record NodeFrame(Key Key, string Title) {
    public sealed record Members(Key Key, string Title, Seq<Key> Nodes) : NodeFrame(Key, Title);

    public sealed record Bounds(Key Key, string Title, SKRect Frame) : NodeFrame(Key, Title);

    public bool Collapsed { get; init; }

    internal Option<SKRect> Framed(HashMap<Key, SKRect> boxes, float margin)
        => this switch {
            Members members => GraphBounds.Enclosing(members.Nodes.Choose(boxes.Find), margin),
            Bounds bounds => bounds.Frame.Standardized,
        };
}

public sealed record GraphNode(Key Key, string Title) {
    public Seq<Port> Inputs { get; init; }
    public Seq<Port> Outputs { get; init; }
    public Option<View> Face { get; init; }
    public Option<Func<GraphLod, View>> Body { get; init; }
    public Option<Vector2> Size { get; init; }
    public Option<Key> Group { get; init; }
    public bool Collapsed { get; init; }
    public Option<int> Rank { get; init; }
    public bool Pinned { get; init; }
    public Option<Icon> Icon { get; init; }
    public HashSet<StyleState> States { get; init; }

    internal Seq<(Port Port, PortDirection Direction, bool Output, int Index)> Slots
        => from side in Seq((Ports: Inputs, Direction: PortDirection.Input), (Ports: Outputs, Direction: PortDirection.Output))
           from slot in side.Ports.Map(static (port, index) => (Port: port, Index: index))
           select (slot.Port, slot.Port.Direction.IfNone(side.Direction), side.Direction.CanEmit, slot.Index);

    internal int Rows(PhysicalAxis flow) => !Collapsed && flow == PhysicalAxis.Horizontal ? 1 + int.Max(Inputs.Count, Outputs.Count) : 1;

    internal static Vector2 SafeCell(Vector2 cell)
        => new(cell.X is > 0f and < float.PositiveInfinity ? cell.X : 1f, cell.Y is > 0f and < float.PositiveInfinity ? cell.Y : 1f);

    internal Vector2 Measure(Vector2 cell, PhysicalAxis flow)
        => Collapsed ? cell : Size.Filter(static size => Figure.Placeable(size) && size.X > 0f && size.Y > 0f)
            .IfNone(() => cell with { Y = cell.Y * Rows(flow) });
}

[SmartEnum]
public sealed partial class PortDirection {
    public static readonly PortDirection Input = new(canReceive: true, canEmit: false);
    public static readonly PortDirection Output = new(canReceive: false, canEmit: true);
    public static readonly PortDirection Bidirectional = new(canReceive: true, canEmit: true);

    public bool CanReceive { get; }
    public bool CanEmit { get; }
}

public closed record PortCardinality {
    public sealed record Single : PortCardinality;

    public sealed record Unlimited : PortCardinality;

    public sealed record Bounded : PortCardinality {
        public int Max { get; }

        internal Bounded(int max) => Max = max;
    }

    public bool Allows(int existingCount)
        => this switch {
            Single => existingCount is < 1,
            Unlimited => true,
            Bounded bounded => existingCount < bounded.Max,
        };

    public static Fin<PortCardinality> AtMost(int max)
        => Fault.Unless(max >= 1, SkiaReason.Range, max).Map<PortCardinality>(_ => new Bounded(max));
}

[SmartEnum]
public sealed partial class PortSide {
    public static readonly PortSide Auto = new();
    public static readonly PortSide Leading = new();
    public static readonly PortSide Trailing = new();
    public static readonly PortSide Top = new();
    public static readonly PortSide Bottom = new();

    public Vector2 OutwardTangent(PhysicalAxis flow, bool output)
        => Map(auto: flow.With(Vector2.Zero, output ? 1f : -1f),
            leading: -Vector2.UnitX, trailing: Vector2.UnitX, top: -Vector2.UnitY, bottom: Vector2.UnitY);
}

[SmartEnum]
public sealed partial class WireDataStyle {
    public static readonly WireDataStyle Item = new();
    public static readonly WireDataStyle List = new();
    public static readonly WireDataStyle Tree = new();
    public static readonly WireDataStyle Graft = new();
    public static readonly WireDataStyle Flatten = new();
}

public sealed record GraphSnapshot(long Revision, Seq<GraphNode> Nodes, Seq<Wire> Wires, Seq<NodeFrame> Frames) {
    private sealed class TopologyIndex {
        internal ILookup<Key, GraphNode> Nodes { get; }
        internal ILookup<Socket, (GraphNode Node, Port Port, PortDirection Direction)> Sockets { get; }
        internal ILookup<Key, Wire> Wires { get; }
        internal ILookup<Key, NodeFrame> Frames { get; }
        internal ILookup<Socket, Wire> BySocket { get; }
        internal ILookup<Key, Wire> ByNode { get; }
        internal Lazy<IBidirectionalGraph<Key, SEquatableEdge<Key>>> Graph { get; }
        internal Lazy<bool> Acyclic { get; }

        internal TopologyIndex(GraphSnapshot snapshot) {
            Nodes = snapshot.Nodes.ToLookup(static node => node.Key);
            Sockets = (from node in snapshot.Nodes
                       from slot in node.Slots
                       select (Socket: new Socket(node.Key, slot.Port.Key), Value: (node, slot.Port, slot.Direction)))
                .ToLookup(static entry => entry.Socket, static entry => entry.Value);
            Wires = snapshot.Wires.ToLookup(static wire => wire.Identity);
            Frames = snapshot.Frames.ToLookup(static frame => frame.Key);
            BySocket = Incidence(snapshot.Wires, static socket => socket);
            ByNode = Incidence(snapshot.Wires, static socket => socket.Node);
            Graph = new(() => ProjectGraph(snapshot.Nodes, snapshot.Wires).ToArrayBidirectionalGraph());
            Acyclic = new(() => Graph.Value.IsDirectedAcyclicGraph());
        }

        private static ILookup<T, Wire> Incidence<T>(Seq<Wire> wires, Func<Socket, T> endpoint) where T : notnull
            => (from wire in wires
                from key in Seq(endpoint(wire.From), endpoint(wire.To)).Distinct()
                select (key, wire)).ToLookup(static entry => entry.key, static entry => entry.wire);
    }

    private static readonly ConditionalWeakTable<GraphSnapshot, TopologyIndex> s_index = [];

    private TopologyIndex Index => s_index.GetValue(this, static snapshot => new TopologyIndex(snapshot));

    // --- [TOPOLOGY]

    public IBidirectionalGraph<Key, SEquatableEdge<Key>> Graph => Index.Graph.Value;

    public bool IsAcyclic => Index.Acyclic.Value;

    public (Seq<Seq<Key>> All, Seq<Seq<Key>> Cyclic) Components => Graph.Components;

    public Seq<Seq<Key>> Islands => new UndirectedBidirectionalGraph<Key, SEquatableEdge<Key>>(Graph).Components;

    public Seq<Key> Sources => toSeq(Graph.Vertices.Where(Graph.IsInEdgesEmpty)).Strict();

    public Seq<Key> Sinks => toSeq(Graph.Vertices.Where(Graph.IsOutEdgesEmpty)).Strict();

    public Seq<Key> Isolated {
        get {
            IBidirectionalGraph<Key, SEquatableEdge<Key>> graph = Graph;
            return toSeq(graph.Vertices.Where(key => graph.IsInEdgesEmpty(key) && graph.IsOutEdgesEmpty(key))).Strict();
        }
    }

    public Fin<Seq<Key>> TopologicalOrder() => Graph.SourceFirst(static cycle => Fault.Of(SkiaReason.Order, cycle));

    public Fin<Seq<Seq<Key>>> Layers() => Graph.Layers(static cycle => Fault.Of(SkiaReason.Order, cycle));

    public Seq<Seq<SEquatableEdge<Key>>> CycleWitnesses(CancellationToken cancellationToken = default) => Graph.CycleWitnesses(cancellationToken);

    public Option<Seq<SEquatableEdge<Key>>> ShortestPath(Key from, Key to, CancellationToken cancellationToken = default)
        => Graph.ShortestPath(from, to, cancellationToken: cancellationToken);

    internal static BidirectionalGraph<Key, SEquatableEdge<Key>> ProjectGraph(Seq<GraphNode> nodes, Seq<Wire> wires) {
        HashSet<Key> keys = toHashSet(nodes.Map(static node => node.Key));
        ILookup<Key, SEquatableEdge<Key>> edges = wires.Filter(wire => keys.Contains(wire.From.Node) && keys.Contains(wire.To.Node))
            .Map(static wire => new SEquatableEdge<Key>(wire.From.Node, wire.To.Node)).Distinct().ToLookup(static edge => edge.Source);
        return nodes.Map(static node => node.Key).Distinct().ToBidirectionalGraph(key => edges[key], allowParallelEdges: false);
    }

    // --- [LOOKUP]

    public Option<GraphNode> FindNode(Key key) => toSeq(Index.Nodes[key]).Head;

    public Option<(GraphNode Node, Port Port, PortDirection Direction)> FindSocket(Socket socket) => toSeq(Index.Sockets[socket]).Head;

    public Option<Wire> FindWire(Key id) => toSeq(Index.Wires[id]).Head;

    public Option<NodeFrame> FindFrame(Key key) => toSeq(Index.Frames[key]).Head;

    internal Fin<Wire> RequireWire(Key id) => FindWire(id).ToFin(Fault.Of(SkiaReason.Missing, id));

    internal Seq<Wire> Without(Key id) => Wires.Filter(wire => wire.Identity != id).Strict();

    public Seq<Wire> ConnectedTo(Socket socket) => toSeq(Index.BySocket[socket]).Strict();

    public Seq<Wire> ConnectedToNode(Key nodeKey) => toSeq(Index.ByNode[nodeKey]).Strict();

    public int Degree(Key nodeKey) => Index.ByNode[nodeKey].Count();
}
