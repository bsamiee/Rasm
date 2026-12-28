using System.Runtime.CompilerServices;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.Editing;
using Rasm.Skia.Media;
using Rasm.Traversals;

namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Graph(Seq<GraphNode> Nodes, Seq<Wire> Wires) {
    private sealed class TopologyIndex {
        internal ILookup<Key, GraphNode> Nodes { get; }
        internal ILookup<Socket, (GraphNode Node, Port Port, PortDirection Direction)> Sockets { get; }
        internal ILookup<Key, Wire> Wires { get; }
        internal ILookup<Key, NodeFrame> Frames { get; }
        internal ILookup<Socket, Wire> BySocket { get; }
        internal ILookup<Key, Wire> ByNode { get; }
        internal HashMap<Key, uint> Types { get; }
        internal Lazy<IBidirectionalGraph<Key, SEquatableEdge<Key>>> Topology { get; }
        internal Lazy<bool> Acyclic { get; }

        internal TopologyIndex(Graph graph) {
            Nodes = graph.Nodes.ToLookup(static node => node.Key);
            Sockets = (from node in graph.Nodes
                       from slot in node.Slots
                       select (Socket: new Socket(node.Key, slot.Port.Key), Value: (node, slot.Port, slot.Direction)))
                .ToLookup(static entry => entry.Socket, static entry => entry.Value);
            Wires = graph.Wires.ToLookup(static wire => wire.Identity);
            Frames = graph.Frames.ToLookup(static frame => frame.Key);
            BySocket = Incidence(graph.Wires, static socket => socket);
            ByNode = Incidence(graph.Wires, static socket => socket.Node);
            Types = toHashMap(graph.Nodes.Bind(static node => node.Slots.Map(static slot => slot.Port.Type.Key)).Distinct().Map(static (type, index) => (type, (uint)index)));
            Topology = new(() => Projected(graph).ToArrayBidirectionalGraph());
            Acyclic = new(() => Topology.Value.IsDirectedAcyclicGraph());
        }

        private static BidirectionalGraph<Key, SEquatableEdge<Key>> Projected(Graph graph) {
            HashSet<Key> keys = toHashSet(graph.Nodes.Map(static node => node.Key));
            ILookup<Key, SEquatableEdge<Key>> edges = graph.Wires.Filter(wire => keys.Contains(wire.From.Node) && keys.Contains(wire.To.Node))
                .Map(static wire => new SEquatableEdge<Key>(wire.From.Node, wire.To.Node)).Distinct().ToLookup(static edge => edge.Source);
            return graph.Nodes.Map(static node => node.Key).Distinct().ToBidirectionalGraph(key => edges[key], allowParallelEdges: false);
        }

        private static ILookup<T, Wire> Incidence<T>(Seq<Wire> wires, Func<Socket, T> endpoint) where T : notnull
            => (from wire in wires
                from key in Seq(endpoint(wire.From), endpoint(wire.To)).Distinct()
                select (key, wire)).ToLookup(static entry => entry.key, static entry => entry.wire);
    }

    private static readonly ConditionalWeakTable<Graph, TopologyIndex> s_index = [];

    public Seq<NodeFrame> Frames { get; init; }

    private TopologyIndex Index => s_index.GetValue(this, static graph => new TopologyIndex(graph));

    // --- [TOPOLOGY]

    public IBidirectionalGraph<Key, SEquatableEdge<Key>> Topology => Index.Topology.Value;

    public bool IsAcyclic => Index.Acyclic.Value;

    public Seq<Seq<Key>> Islands => new UndirectedBidirectionalGraph<Key, SEquatableEdge<Key>>(Topology).Components;

    public Seq<Key> Sources => toSeq(Topology.Vertices.Where(Topology.IsInEdgesEmpty)).Strict();

    public Seq<Key> Sinks => toSeq(Topology.Vertices.Where(Topology.IsOutEdgesEmpty)).Strict();

    public Fin<Seq<Key>> TopologicalOrder() => Topology.SourceFirst(static cycle => Fault.Of(GraphReason.Order, cycle));

    public Fin<Seq<Seq<Key>>> Layers() => Topology.Layers(static cycle => Fault.Of(GraphReason.Order, cycle));

    // --- [LOOKUP]

    public Option<GraphNode> FindNode(Key key) => toSeq(Index.Nodes[key]).Head;

    public Option<(GraphNode Node, Port Port, PortDirection Direction)> FindSocket(Socket socket) => toSeq(Index.Sockets[socket]).Head;

    public Option<Wire> FindWire(Key id) => toSeq(Index.Wires[id]).Head;

    public Option<NodeFrame> FindFrame(Key key) => toSeq(Index.Frames[key]).Head;

    public Seq<Wire> ConnectedTo(Socket socket) => toSeq(Index.BySocket[socket]).Strict();

    public Seq<Wire> ConnectedTo(Key node) => toSeq(Index.ByNode[node]).Strict();

    // --- [EDITS]

    public Fin<Graph> Disconnected(Key wire)
        => FindWire(wire).ToFin(Fault.Of(GraphReason.Missing, wire)).Map(_ => this with { Wires = Wires.Filter(held => held.Identity != wire).Strict() });

    internal DataSeries Series(PortType type) => new(Index.Types.Find(type.Key).IfNone(0u)) { Color = type.Color };
}
