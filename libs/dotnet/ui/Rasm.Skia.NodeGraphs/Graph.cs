using System.ComponentModel;
using System.Globalization;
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

[Description("What wires a graph may hold")]
public sealed record GraphSchema {
    public bool Acyclic { get; init; }
    public bool SelfLoops { get; init; }

    [Description("Whether several wires join the same two nodes")]
    public ParallelWires Parallel { get; init; } = ParallelWires.DistinctPorts;

    [Description("Whether a wire runs from an output to an input. The error it gives is what a person reads and hears")]
    public Func<Port, Port, Fin<Unit>> Accepts { get; init; } = static (output, input) => Fault.Unless(output.Type == input.Type, GraphReason.Mismatch, input.Title);
}

[Description("Where wires meet a node. Wires join ports of one type, unless the schema of the graph says otherwise")]
public sealed record Port(Key Key, Key Type) {
    public Option<string> Name { get; init; }

    [Description("What it belongs to among the inputs of its node, as a list of them shows it")]
    public Option<string> Section { get; init; }

    public Option<string> Help { get; init; }

    [Description("Whether its node always takes something here. A wire that ends here goes to another node or gives way to another wire, and is never just taken off")]
    public bool Required { get; init; }

    [Description("Whether wires both start and end here")]
    public bool Bidirectional { get; init; }

    [Description("How many wires it holds. Unless stated, an input holds one and an output any number. A port that holds one gives it up for the next")]
    public Option<int> Limit { get; init; }

    [Description("Where on the edge of the node it is. Ports at the middle of one side are spread along that")]
    public Option<UnitPoint> Side { get; init; }

    internal string Title => Name.IfNone(Key.Identifier);
}

[Description("Names a port by its node and its own key")]
public sealed record PortKey(Key Node, Key Port) {
    [Description("The same as one key, which a selection holds")]
    public Key Identity => Key.Composed(Node, Port);
}

public sealed record Wire(PortKey From, PortKey To) {
    [Description("Keeps it the same wire while its ends move, and tells wires between the same ports apart")]
    public Option<Key> Id { get; init; }

    [Description("Places it goes through on its way")]
    public Seq<Vector2> Waypoints { get; init; }

    public Option<string> Label { get; init; }
    public Option<string> Description { get; init; }
    public Option<RouteMode> Routing { get; init; }
    public Option<float> HitWidth { get; init; }
    public Option<float> Clearance { get; init; }
    public HashSet<StyleState> States { get; init; }

    public Key Identity => Id.IfNone(() => Key.Composed(From.Node, From.Port, To.Node, To.Port));
}

[Description("Holds nodes together under a title, and stands for them once it is collapsed")]
public sealed record NodeFrame(Key Key, string Title, Seq<Key> Nodes) {
    [Description("Its box, in place of one around its nodes")]
    public Option<SKRect> Bounds { get; init; }
}

public sealed record GraphNode(Key Key, string Title) {
    public Seq<Port> Inputs { get; init; }
    public Seq<Port> Outputs { get; init; }

    [Description("Its extent, in place of a row for its title and one for each pair of ports")]
    public Option<Vector2> Size { get; init; }

    [Description("The layer it takes in a layered layout")]
    public Option<int> Rank { get; init; }

    [Description("What it is one of, by which whoever keeps the graph makes the thing a new node stands for")]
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

[Description("""
    Nodes, the wires between their ports, and how a person arranged them. An edit gives another graph or the reason it refuses.
    Values of another kind are edited as one through the Snapshot of their editor: In reads the graph from the value, and writes back what Since finds changed
    """)]
public sealed record Graph(Seq<GraphNode> Nodes, Seq<Wire> Wires) {
    private sealed class Lookup(Graph graph) {
        internal ILookup<Key, GraphNode> Nodes { get; } = graph.Nodes.ToLookup(static node => node.Key);
        internal ILookup<PortKey, Slot> Slots { get; } = graph.Nodes.Bind(static node => node.Slots).ToLookup(static slot => slot.Key);
        internal ILookup<Key, Wire> Wires { get; } = graph.Wires.ToLookup(static wire => wire.Identity);
        internal ILookup<PortKey, Wire> WiresByPort { get; } = Incidence(graph.Wires, static port => port);
        internal ILookup<Key, Wire> WiresByNode { get; } = Incidence(graph.Wires, static port => port.Node);
        internal HashMap<Key, uint> Types { get; } = toHashMap(graph.Nodes.Bind(static node => node.Slots).Map(static slot => slot.Port.Type).Distinct()
            .Map(static (type, index) => (type, (uint)index)));
        internal Lazy<IBidirectionalGraph<Key, SEquatableEdge<Key>>> Topology { get; } = new(() => {
            ILookup<Key, SEquatableEdge<Key>> edges = graph.Wires.Filter(wire => graph.FindNode(wire.From.Node).IsSome && graph.FindNode(wire.To.Node).IsSome)
                .Map(static wire => new SEquatableEdge<Key>(wire.From.Node, wire.To.Node)).Distinct().ToLookup(static edge => edge.Source);
            return graph.Nodes.Map(static node => node.Key).Distinct().ToBidirectionalGraph(key => edges[key], allowParallelEdges: false).ToArrayBidirectionalGraph();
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

    [Description("Corners of the nodes a person placed. The layout places the others and leaves these alone")]
    public HashMap<Key, Vector2> Placed { get; init; }

    [Description("Nodes shown by their title alone, and frames shown in place of their nodes")]
    public HashSet<Key> Collapsed { get; init; }

    private Lookup Held => s_lookups.GetValue(this, static graph => new Lookup(graph));

    // --- [TOPOLOGY]

    [Description("Which nodes feed which, for the graph algorithms of QuikGraph")]
    public IBidirectionalGraph<Key, SEquatableEdge<Key>> Topology => Held.Topology.Value;

    public bool IsAcyclic => Held.Acyclic.Value;

    public Seq<Seq<Key>> Islands => new UndirectedBidirectionalGraph<Key, SEquatableEdge<Key>>(Topology).Components;

    // --- [READS]

    public Option<GraphNode> FindNode(Key key) => toSeq(Held.Nodes[key]).Head;

    public Option<Port> FindPort(PortKey key) => FindSlot(key).Map(static slot => slot.Port);

    public Option<Wire> FindWire(Key identity) => toSeq(Held.Wires[identity]).Head;

    public Option<NodeFrame> FindFrame(Key key) => Frames.Find(frame => frame.Key == key);

    public Seq<Wire> ConnectedTo(PortKey port) => toSeq(Held.WiresByPort[port]).Strict();

    public Seq<Wire> ConnectedTo(Key node) => toSeq(Held.WiresByNode[node]).Strict();

    [Description("Nodes and wires it has and an earlier graph did not, and those it has no more. A wire with an end that moved is among both")]
    public (Seq<GraphNode> Added, Seq<GraphNode> Removed, Seq<Wire> Connected, Seq<Wire> Disconnected) Since(Graph earlier) {
        return (Nodes.Filter(node => earlier.FindNode(node.Key).IsNone).Strict(), earlier.Nodes.Filter(node => FindNode(node.Key).IsNone).Strict(),
            Wires.Filter(wire => !Joins(earlier, wire)).Strict(), earlier.Wires.Filter(wire => !Joins(this, wire)).Strict());

        static bool Joins(Graph graph, Wire wire) => graph.FindWire(wire.Identity).Exists(held => held.From == wire.From && held.To == wire.To);
    }

    [Description("The key itself where nothing has it, else one like it with a number")]
    public Key Unused(Key key)
        => Enumerable.InfiniteSequence(2u, 1u).Select(number => key is Key.Named { Name: var name }
                ? new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{name} {number}")) : new Key.Ordinal(number).Under(key))
            .Prepend(key).First(free => FindNode(free).IsNone && FindWire(free).IsNone && FindFrame(free).IsNone);

    internal Option<Slot> FindSlot(PortKey key) => toSeq(Held.Slots[key]).Head;

    internal Option<Slot> SlotAt(Key identity) => Nodes.Bind(static node => node.Slots).Find(slot => slot.Key.Identity == identity);

    [Description("Whether a wire can be taken off with nothing in its place")]
    internal bool IsLoose(Wire wire) => FindPort(wire.To).ForAll(static port => !port.Required);

    [Description("Whether a node has ports for the wire or port it is to go on")]
    internal bool Fits(GraphNode node, Option<Key> at) {
        return at.Bind(FindWire).Map(wire => FindPort(wire.From).Exists(Takes) && FindPort(wire.To).Exists(Gives))
            .IfNone(() => at.Bind(SlotAt).ForAll(slot => (slot.Emits && Takes(slot.Port)) || (slot.Receives && Gives(slot.Port))));

        bool Takes(Port from) => node.Slots.Exists(slot => slot.Receives && Schema.Accepts(from, slot.Port).IsSucc);

        bool Gives(Port to) => node.Slots.Exists(slot => slot.Emits && Schema.Accepts(slot.Port, to).IsSucc);
    }

    internal uint TypeOrdinal(Key type) => Held.Types.Find(type).IfNone(0u);

    // --- [WIRES]

    [Description("Adds a wire, or puts it in place of another")]
    public Fin<Graph> Connected(Wire wire, Option<Key> replacing = default) {
        Graph kept = replacing.Map(id => Without(id)).IfNone(this);
        Wire joined = Schema.Parallel == ParallelWires.Allowed && wire.Id.IsNone ? wire with { Id = Some(kept.Unused(wire.Identity)).Filter(id => id != wire.Identity) } : wire;
        return from source in FindSlot(joined.From).ToFin(Fault.Of(GraphReason.Missing, joined.From.Port.Identifier))
               from target in FindSlot(joined.To).ToFin(Fault.Of(GraphReason.Missing, joined.To.Port.Identifier))
               from forward in Fault.Unless(source.Emits && target.Receives, GraphReason.Direction, target.Title)
               from apart in Fault.Unless(Schema.SelfLoops || joined.From.Node != joined.To.Node, GraphReason.SelfLoop, target.Title)
               from fit in Schema.Accepts(source.Port, target.Port)
               from single in Fault.Unless(kept.FindWire(joined.Identity).IsNone && Schema.Parallel.Switch(
                   (kept.Wires, joined),
                   forbidden: static held => !held.Wires.Exists(other => other.From.Node == held.joined.From.Node && other.To.Node == held.joined.To.Node),
                   distinctPorts: static held => !held.Wires.Exists(other => other.From == held.joined.From && other.To == held.joined.To),
                   allowed: static _ => true), GraphReason.Repeated, target.Title)
               let others = target.Room is 1 ? kept.Wires.Filter(other => other.To != joined.To).Strict() : kept.Wires
               from leaving in Fault.Unless(others.Count(other => other.From == joined.From) < source.Room, GraphReason.Full, source.Title)
               from arriving in Fault.Unless(others.Count(other => other.To == joined.To) < target.Room, GraphReason.Full, target.Title)
               let next = kept with { Wires = others.Add(joined) }
               from ordered in Fault.Unless(!Schema.Acyclic || (joined.From.Node != joined.To.Node && (others.Count == Wires.Count && IsAcyclic
                   ? Topology.ShortestPath(joined.To.Node, joined.From.Node, cancellationToken: CancellationToken.None).IsNone : next.IsAcyclic)), GraphReason.Cycle, target.Title)
               select next;
    }

    [Description("Joins two ports, whichever of them a wire can start from")]
    public Fin<Graph> Connected(PortKey one, PortKey other)
        => Connected(FindSlot(one).Exists(static slot => slot.Emits) && FindSlot(other).ForAll(static slot => slot.Receives) ? new Wire(one, other) : new Wire(other, one));

    [Description("Takes the end of a wire that fits to another port")]
    public Fin<Graph> Rewired(Key wire, PortKey to)
        => from held in FindWire(wire).ToFin(Fault.Of(GraphReason.Missing, wire.Identifier))
           from slot in FindSlot(to).ToFin(Fault.Of(GraphReason.Missing, to.Port.Identifier))
           from next in Connected(slot.Receives ? held with { To = to } : held with { From = to }, wire)
           select next;

    // --- [NODES]

    [Description("Adds a node. At a wire it goes between the two ends and into the frame both are in, at a port it is joined to that, and at a node it goes on it, below whatever was there first")]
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

    private Fin<Graph> Joined(PortKey port, GraphNode node)
        => node.Slots.FoldWhile(Fin.Fail<Graph>(Fault.Of(GraphReason.Mismatch, node.Title)),
            (found, slot) => found | Connected(port, slot.Key), static step => step.State.IsFail);

    [Description("Shows another input on a node")]
    public Graph With(Key node, Port input)
        => FindPort(new PortKey(node, input.Key)).IsSome ? this : this with { Nodes = Nodes.Map(held => held.Key == node ? held with { Inputs = held.Inputs.Add(input) } : held).Strict() };

    [Description("Drops nodes with their wires, wires, and frames, which leave their nodes")]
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

    // --- [ARRANGING]

    [Description("Puts a frame around nodes, taking them out of the frames they were in")]
    public Graph Framed(NodeFrame frame) => this with { Frames = Unframed(toHashSet(frame.Nodes)).Filter(held => held.Key != frame.Key).Strict().Add(frame) };

    private Seq<NodeFrame> Unframed(HashSet<Key> nodes)
        => Frames.Map(frame => frame with { Nodes = frame.Nodes.Filter(node => !nodes.Contains(node)).Strict() })
            .Filter(static frame => !frame.Nodes.IsEmpty || frame.Bounds.IsSome);

    [Description("Collapses nodes and frames, or shows them whole")]
    public Graph Folded(bool collapsed, params Seq<Key> keys) => this with { Collapsed = collapsed ? Collapsed.Union(keys) : Collapsed.Except(keys) };

    [Description("Hands nodes a person placed back to the layout")]
    public Graph Released(params Seq<Key> nodes) => this with { Placed = Placed.RemoveRange(nodes) };
}
