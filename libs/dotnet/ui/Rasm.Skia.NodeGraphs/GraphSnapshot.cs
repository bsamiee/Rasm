using System.Runtime.CompilerServices;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.Editing;
using Rasm.Skia.Media;
using Rasm.Traversals;

namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GraphSnapshot(long Revision, Seq<GraphNode> Nodes, Seq<Wire> Wires, Seq<NodeFrame> Frames) {
    private sealed class TopologyIndex {
        internal ILookup<Key, GraphNode> Nodes { get; }
        internal ILookup<Socket, (GraphNode Node, Port Port, PortDirection Direction)> Sockets { get; }
        internal ILookup<Key, Wire> Wires { get; }
        internal ILookup<Key, NodeFrame> Frames { get; }
        internal ILookup<Socket, Wire> BySocket { get; }
        internal ILookup<Key, Wire> ByNode { get; }
        internal HashMap<Key, uint> Types { get; }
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
            Types = toHashMap(snapshot.Nodes.Bind(static node => node.Slots.Map(static slot => slot.Port.Type.Key)).Distinct().Map(static (type, index) => (type, (uint)index)));
            Graph = new(() => Projected(snapshot).ToArrayBidirectionalGraph());
            Acyclic = new(() => Graph.Value.IsDirectedAcyclicGraph());
        }

        private static BidirectionalGraph<Key, SEquatableEdge<Key>> Projected(GraphSnapshot snapshot) {
            HashSet<Key> keys = toHashSet(snapshot.Nodes.Map(static node => node.Key));
            ILookup<Key, SEquatableEdge<Key>> edges = snapshot.Wires.Filter(wire => keys.Contains(wire.From.Node) && keys.Contains(wire.To.Node))
                .Map(static wire => new SEquatableEdge<Key>(wire.From.Node, wire.To.Node)).Distinct().ToLookup(static edge => edge.Source);
            return snapshot.Nodes.Map(static node => node.Key).Distinct().ToBidirectionalGraph(key => edges[key], allowParallelEdges: false);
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

    public Fin<Seq<Key>> TopologicalOrder() => Graph.SourceFirst(static cycle => Fault.Of(GraphReason.Order, cycle));

    public Fin<Seq<Seq<Key>>> Layers() => Graph.Layers(static cycle => Fault.Of(GraphReason.Order, cycle));

    public Seq<Seq<SEquatableEdge<Key>>> CycleWitnesses(CancellationToken cancellationToken = default) => Graph.CycleWitnesses(cancellationToken);

    public Option<Seq<SEquatableEdge<Key>>> ShortestPath(Key from, Key to, CancellationToken cancellationToken = default)
        => Graph.ShortestPath(from, to, cancellationToken: cancellationToken);

    // --- [LOOKUP]

    public Option<GraphNode> FindNode(Key key) => toSeq(Index.Nodes[key]).Head;

    public Option<(GraphNode Node, Port Port, PortDirection Direction)> FindSocket(Socket socket) => toSeq(Index.Sockets[socket]).Head;

    public Option<Wire> FindWire(Key id) => toSeq(Index.Wires[id]).Head;

    public Option<NodeFrame> FindFrame(Key key) => toSeq(Index.Frames[key]).Head;

    internal Fin<Wire> RequireWire(Key id) => FindWire(id).ToFin(Fault.Of(GraphReason.Missing, id));

    internal Seq<Wire> Without(Key id) => Wires.Filter(wire => wire.Identity != id).Strict();

    public Seq<Wire> ConnectedTo(Socket socket) => toSeq(Index.BySocket[socket]).Strict();

    public Seq<Wire> ConnectedToNode(Key nodeKey) => toSeq(Index.ByNode[nodeKey]).Strict();

    public int Degree(Key nodeKey) => Index.ByNode[nodeKey].Count();

    internal DataSeries Series(PortType type) => new(Index.Types.Find(type.Key).IfNone(0u)) { Color = type.Color };
}
