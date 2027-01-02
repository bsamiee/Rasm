using System.Numerics;
using System.Runtime.CompilerServices;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ParallelWires {
    public static readonly ParallelWires Forbidden = new();
    public static readonly ParallelWires DistinctPorts = new();
    public static readonly ParallelWires Allowed = new();
}

public sealed record GraphSchema {
    public bool Acyclic { get; init; }
    public bool SelfLoops { get; init; }
    public ParallelWires Parallel { get; init; } = ParallelWires.DistinctPorts;
    public Func<Port, Port, Fin<Unit>> Accepts { get; init; } = static (output, input) => Fault.Unless(output.Type == input.Type, GraphReason.Mismatch, input.Title);
}

public sealed record Port(Key Key, Key Type) {
    public Option<string> Name { get; init; }
    public Option<string> Section { get; init; }
    public Option<string> Help { get; init; }
    public bool Required { get; init; }
    public bool Bidirectional { get; init; }
    public Option<int> Limit { get; init; }
    public Option<UnitPoint> Side { get; init; }

    internal string Title => Name.IfNone(Key.Identifier);
}

public sealed record PortKey(Key Node, Key Port) {
    public Key Identity => Key.Composed(Node, Port);
}

public sealed record Wire(PortKey From, PortKey To) {
    public Option<Key> Id { get; init; }
    public Seq<Vector2> Waypoints { get; init; }
    public Option<string> Label { get; init; }
    public Option<string> Description { get; init; }
    public Option<RouteMode> Routing { get; init; }
    public Option<float> HitWidth { get; init; }
    public Option<float> Clearance { get; init; }
    public HashSet<StyleState> States { get; init; }

    public Key Identity => Id.IfNone(() => Key.Composed(From.Node, From.Port, To.Node, To.Port));
}

public sealed record NodeFrame(Key Key, string Title, Seq<Key> Nodes) {
    public Option<SKRect> Bounds { get; init; }
}

public sealed record GraphNode(Key Key, string Title) {
    public Seq<Port> Inputs { get; init; }
    public Seq<Port> Outputs { get; init; }
    public Option<Vector2> Size { get; init; }
    public Option<int> Rank { get; init; }
    public Option<Key> Kind { get; init; }
    public Option<Icon> Icon { get; init; }
    public HashSet<StyleState> States { get; init; }

    internal Seq<Slot> Slots => Inputs.Map((port, index) => new Slot(this, port, Output: false, index)) + Outputs.Map((port, index) => new Slot(this, port, Output: true, index));

    internal int Rows(PhysicalAxis flow) => flow == PhysicalAxis.Horizontal ? 1 + int.Max(Inputs.Count, Outputs.Count) : 1;

    internal Vector2 Measured(GraphLayout layout, bool collapsed)
        => collapsed ? layout.Cell : Size.Filter(static size => Figure.Placeable(size) && size is { X: > 0f, Y: > 0f })
            .IfNone(() => layout.Cell with { Y = layout.Cell.Y * Rows(layout.Flow) });
}

internal sealed record Slot(GraphNode Node, Port Port, bool Output, int Index) {
    internal PortKey Key => new(Node.Key, Port.Key);
    internal bool Receives => !Output || Port.Bidirectional;
    internal bool Emits => Output || Port.Bidirectional;
    internal int Room => Port.Limit.IfNone(Output ? int.MaxValue : 1);
    internal string Title => $"{Node.Title} {Port.Title}";
}

public sealed record Graph(Seq<GraphNode> Nodes, Seq<Wire> Wires) {
    private sealed class Lookup(Graph graph, Seq<Slot> slots) {
        internal HashMap<Key, GraphNode> Nodes { get; } = toHashMap(graph.Nodes.Map(static node => (node.Key, node)));
        internal HashMap<PortKey, Slot> Slots { get; } = toHashMap(slots.Map(static slot => (slot.Key, slot)));
        internal Lazy<HashMap<Key, Slot>> Identities { get; } = new(() => toHashMap(slots.Map(static slot => (slot.Key.Identity, slot))));
        internal HashMap<Key, Wire> Wires { get; } = toHashMap(graph.Wires.Map(static wire => (wire.Identity, wire)));
        internal ILookup<PortKey, Wire> WiresByPort { get; } = Incidence(graph.Wires, static port => port);
        internal ILookup<Key, Wire> WiresByNode { get; } = Incidence(graph.Wires, static port => port.Node);

        internal HashMap<Key, uint> Types { get; } = toHashMap(slots.Map(static slot => slot.Port.Type).Distinct()
            .Map(static (type, index) => (type, (uint)index)));

        internal Lazy<IBidirectionalGraph<Key, SEquatableEdge<Key>>> Topology { get; } = new(() => {
            Lookup held = graph.Held;
            return graph.Nodes.Map(static node => node.Key).Distinct().ToBidirectionalGraph(key => held.WiresByNode[key]
                .Where(wire => wire.From.Node == key && held.Nodes.ContainsKey(wire.To.Node))
                .Select(static wire => new SEquatableEdge<Key>(wire.From.Node, wire.To.Node)).Distinct(), allowParallelEdges: false).ToArrayBidirectionalGraph();
        });

        internal Lazy<bool> Acyclic { get; } = new(() => graph.Topology.IsDirectedAcyclicGraph());

        private static ILookup<T, Wire> Incidence<T>(Seq<Wire> wires, Func<PortKey, T> end) where T : notnull
            => (from wire in wires
                from key in Seq(end(wire.From), end(wire.To)).Distinct()
                select (key, wire)).ToLookup(static entry => entry.key, static entry => entry.wire);
    }

    private static readonly ConditionalWeakTable<Graph, Lookup> s_lookups = [];

    public static Graph Empty { get; } = new([], []);

    public GraphSchema Schema { get; init; } = new();
    public Seq<NodeFrame> Frames { get; init; }
    public HashMap<Key, Vector2> Placed { get; init; }
    public HashSet<Key> Collapsed { get; init; }

    public IBidirectionalGraph<Key, SEquatableEdge<Key>> Topology => Held.Topology.Value;
    public bool IsAcyclic => Held.Acyclic.Value;

    private Lookup Held => s_lookups.GetValue(this, static graph => new Lookup(graph, graph.Nodes.Bind(static node => node.Slots).Strict()));

    private Seq<NodeFrame> Unframed(HashSet<Key> nodes)
        => Frames.Map(frame => frame with { Nodes = frame.Nodes.Filter(node => !nodes.Contains(node)).Strict() })
            .Filter(static frame => !frame.Nodes.IsEmpty || frame.Bounds.IsSome);

    // --- [READS]

    public Seq<Seq<Key>> Islands(CancellationToken cancellationToken = default)
        => new UndirectedBidirectionalGraph<Key, SEquatableEdge<Key>>(Topology).Components(cancellationToken);

    public Option<GraphNode> FindNode(Key key) => Held.Nodes.Find(key);
    public Option<Port> FindPort(PortKey key) => FindSlot(key).Map(static slot => slot.Port);
    public Option<Wire> FindWire(Key identity) => Held.Wires.Find(identity);
    public Option<NodeFrame> FindFrame(Key key) => Frames.Find(frame => frame.Key == key);

    public Seq<Wire> ConnectedTo(PortKey port) => toSeq(Held.WiresByPort[port]).Strict();
    public Seq<Wire> ConnectedTo(Key node) => toSeq(Held.WiresByNode[node]).Strict();

    public (Seq<GraphNode> Added, Seq<GraphNode> Removed, Seq<Wire> Connected, Seq<Wire> Disconnected) Since(Graph earlier) {
        return (Nodes.Filter(node => earlier.FindNode(node.Key).IsNone).Strict(), earlier.Nodes.Filter(node => FindNode(node.Key).IsNone).Strict(),
            Wires.Filter(wire => !Joins(earlier, wire)).Strict(), earlier.Wires.Filter(wire => !Joins(this, wire)).Strict());

        static bool Joins(Graph graph, Wire wire) => graph.FindWire(wire.Identity).Exists(held => held.From == wire.From && held.To == wire.To);
    }

    public Key Unused(Key key) => Candidates(key).First(free => FindWire(free).IsNone);

    private System.Collections.Generic.IEnumerable<Key> Candidates(Key key)
        => Enumerable.InfiniteSequence(2u, 1u).Select(number => key is Key.Named { Name: var name }
                ? new Key.Named($"{name} {number}") : new Key.Ordinal(number).Under(key))
            .Prepend(key).Where(free => FindNode(free).IsNone && FindFrame(free).IsNone);

    internal Option<Slot> FindSlot(PortKey key) => Held.Slots.Find(key);
    internal Option<Slot> SlotAt(Key identity) => Held.Identities.Value.Find(identity);
    internal bool IsLoose(Wire wire) => FindPort(wire.To).ForAll(static port => !port.Required);

    internal bool Fits(GraphNode node, Option<Key> at) {
        return at.Bind(FindWire).Map(wire => FindPort(wire.From).Exists(Takes) && FindPort(wire.To).Exists(Gives))
            .IfNone(() => at.Bind(SlotAt).ForAll(slot => (slot.Emits && Takes(slot.Port)) || (slot.Receives && Gives(slot.Port))));

        bool Takes(Port from) => node.Slots.Exists(slot => slot.Receives && Schema.Accepts(from, slot.Port).IsSucc);

        bool Gives(Port to) => node.Slots.Exists(slot => slot.Emits && Schema.Accepts(slot.Port, to).IsSucc);
    }

    internal uint TypeOrdinal(Key type) => Held.Types.Find(type).IfNone(0u);

    // --- [WIRES]

    internal bool Permits(PortKey from, PortKey to, Option<Key> replacing)
        => Schema.Parallel.Switch((Held, From: from, To: to, Replacing: replacing),
            forbidden: static state => !state.Held.WiresByNode[state.From.Node].Any(other => other.From.Node == state.From.Node && other.To.Node == state.To.Node && state.Replacing != Some(other.Identity)),
            distinctPorts: static state => !state.Held.WiresByPort[state.From].Any(other => other.From == state.From && other.To == state.To && state.Replacing != Some(other.Identity)),
            allowed: static _ => true);

    public Fin<Graph> Connected(Wire wire, Option<Key> replacing = default) {
        bool Kept(Wire other) => replacing.IsNone || replacing != Some(other.Identity);
        bool Free(Key id) => !FindWire(id).Exists(Kept);
        Wire joined = Schema.Parallel == ParallelWires.Allowed && wire.Id.IsNone
            ? wire with { Id = Some(Candidates(wire.Identity).First(Free)).Filter(id => id != wire.Identity) } : wire;
        return from source in FindSlot(joined.From).ToFin(Fault.Of(GraphReason.Missing, joined.From.Port.Identifier))
               from target in FindSlot(joined.To).ToFin(Fault.Of(GraphReason.Missing, joined.To.Port.Identifier))
               from forward in Fault.Unless(source.Emits && target.Receives, GraphReason.Direction, target.Title)
               from apart in Fault.Unless(Schema.SelfLoops || joined.From.Node != joined.To.Node, GraphReason.SelfLoop, target.Title)
               from fit in Schema.Accepts(source.Port, target.Port)
               from single in Fault.Unless(Free(joined.Identity) && Permits(joined.From, joined.To, replacing), GraphReason.Repeated, target.Title)
               let incoming = target.Room is int.MaxValue ? 0 : Held.WiresByPort[joined.To].Where(other => other.To == joined.To && Kept(other)).Take(target.Room).Count()
               let replaces = target.Room is 1 && incoming > 0
               from leaving in Fault.Unless(source.Room is int.MaxValue || Held.WiresByPort[joined.From]
                   .Where(other => other.From == joined.From && (!replaces || other.To != joined.To) && Kept(other)).Take(source.Room).Count() < source.Room, GraphReason.Full, source.Title)
               from arriving in Fault.Unless(replaces || incoming < target.Room, GraphReason.Full, target.Title)
               let others = replaces || replacing.IsSome ? Wires.Filter(other => (!replaces || other.To != joined.To) && Kept(other)).Strict() : Wires
               let next = this with { Wires = others.Add(joined) }
               from ordered in Fault.Unless(!Schema.Acyclic || (joined.From.Node != joined.To.Node && (others.Count == Wires.Count && IsAcyclic
                   ? Topology.ShortestPath(joined.To.Node, joined.From.Node, cancellationToken: CancellationToken.None).IsNone : next.IsAcyclic)), GraphReason.Cycle, target.Title)
               select next;
    }

    public Fin<Graph> Connected(PortKey one, PortKey other) => Connected(Directed(one, other, FindSlot(other).ForAll(static slot => slot.Receives)));

    internal Wire Directed(PortKey one, PortKey other, bool receives)
        => receives && FindSlot(one).Exists(static slot => slot.Emits) ? new Wire(one, other) : new Wire(other, one);

    public Fin<Graph> Rewired(Key wire, PortKey to)
        => from held in FindWire(wire).ToFin(Fault.Of(GraphReason.Missing, wire.Identifier))
           from slot in FindSlot(to).ToFin(Fault.Of(GraphReason.Missing, to.Port.Identifier))
           from next in Connected(slot.Receives ? held with { To = to } : held with { From = to }, wire)
           select next;

    // --- [NODES]

    public Fin<Graph> Added(GraphNode node, Option<Key> at = default) {
        Graph grown = this with { Nodes = Nodes.Add(node) };
        return Fault.Unless(FindNode(node.Key).IsNone, GraphReason.Repeated, node.Title).Bind(_ => (at.Bind(FindWire).Map(Between)
            || at.Bind(SlotAt).Map(slot => grown.Joined(slot.Key, node))
            || at.Bind(FindNode).Bind(below => below.Slots.Find(slot => slot.Emits && node.Slots.Exists(taker => taker.Receives && Schema.Accepts(slot.Port, taker.Port).IsSucc)))
                .Map(slot => ConnectedTo(slot.Key).Find(wire => wire.From == slot.Key && Fits(node, wire.Identity)).Map(Between).IfNone(() => grown.Joined(slot.Key, node)))).IfNone(grown));

        Fin<Graph> Between(Wire wire)
            => (grown with {
                Frames = Frames.Map(frame => frame.Nodes.Exists(wire.From.Node.Equals) && frame.Nodes.Exists(wire.To.Node.Equals)
                    ? frame with { Nodes = frame.Nodes.Add(node.Key) } : frame).Strict(),
            }).Without(wire.Identity).Joined(wire.From, node).Bind(next => next.Joined(wire.To, node));
    }

    public Graph With(Key node, Port input)
        => FindPort(new PortKey(node, input.Key)).IsSome ? this : this with { Nodes = Nodes.Map(held => held.Key == node ? held with { Inputs = held.Inputs.Add(input) } : held).Strict() };

    public Graph Without(params Seq<Key> keys) {
        HashSet<Key> gone = toHashSet(keys);
        return this with {
            Nodes = Nodes.Filter(node => !gone.Contains(node.Key)).Strict(),
            Wires = Wires.Filter(wire => !gone.Contains(wire.Identity) && !gone.Contains(wire.From.Node) && !gone.Contains(wire.To.Node)).Strict(),
            Frames = Unframed(gone).Filter(frame => !gone.Contains(frame.Key)).Strict(),
            Placed = Placed.RemoveRange(keys),
            Collapsed = Collapsed.Except(gone),
        };
    }

    private Fin<Graph> Joined(PortKey port, GraphNode node)
        => node.Slots.FoldWhile(Fin.Fail<Graph>(Fault.Of(GraphReason.Mismatch, node.Title)),
            (found, slot) => found | Connected(port, slot.Key), static step => step.State.IsFail);

    // --- [ARRANGING]

    public Graph Framed(NodeFrame frame) => this with { Frames = Unframed(toHashSet(frame.Nodes)).Filter(held => held.Key != frame.Key).Strict().Add(frame) };
    public Graph Folded(bool collapsed, params Seq<Key> keys) => this with { Collapsed = collapsed ? Collapsed.Union(keys) : Collapsed.Except(keys) };
    public Graph Released(params Seq<Key> nodes) => this with { Placed = Placed.RemoveRange(nodes) };
}
