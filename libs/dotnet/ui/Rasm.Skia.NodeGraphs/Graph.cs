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
    public static GraphSchema Default { get; } = new();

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
    private sealed class Lookup {
        internal ILookup<Key, GraphNode> Nodes { get; }
        internal ILookup<PortKey, Slot> Slots { get; }
        internal ILookup<Key, Wire> Wires { get; }
        internal ILookup<PortKey, Wire> WiresByPort { get; }
        internal ILookup<Key, Wire> WiresByNode { get; }
        internal HashMap<Key, uint> Types { get; }
        internal Lazy<IBidirectionalGraph<Key, SEquatableEdge<Key>>> Topology { get; }
        internal Lazy<bool> Acyclic { get; }

        internal Lookup(Graph graph) {
            Seq<Slot> slots = graph.Nodes.Bind(static node => node.Slots).Strict();
            Nodes = graph.Nodes.ToLookup(static node => node.Key);
            Slots = slots.ToLookup(static slot => slot.Key);
            Wires = graph.Wires.ToLookup(static wire => wire.Identity);
            WiresByPort = Incidence(graph.Wires, static port => port);
            WiresByNode = Incidence(graph.Wires, static port => port.Node);
            Types = toHashMap(slots.Map(static slot => slot.Port.Type).Distinct().Map(static (type, index) => (type, (uint)index)));
            Topology = new(() => {
                ILookup<Key, SEquatableEdge<Key>> edges = graph.Wires.Filter(wire => Nodes.Contains(wire.From.Node) && Nodes.Contains(wire.To.Node))
                    .Map(static wire => new SEquatableEdge<Key>(wire.From.Node, wire.To.Node)).Distinct().ToLookup(static edge => edge.Source);
                return graph.Nodes.Map(static node => node.Key).Distinct().ToBidirectionalGraph(key => edges[key], allowParallelEdges: false).ToArrayBidirectionalGraph();
            });
            Acyclic = new(() => Topology.Value.IsDirectedAcyclicGraph());
        }

        private static ILookup<T, Wire> Incidence<T>(Seq<Wire> wires, Func<PortKey, T> end) where T : notnull
            => (from wire in wires
                from key in Seq(end(wire.From), end(wire.To)).Distinct()
                select (key, wire)).ToLookup(static entry => entry.key, static entry => entry.wire);
    }

    private static readonly ConditionalWeakTable<Graph, Lookup> s_lookups = [];

    public static Graph Empty { get; } = new([], []);

    public GraphSchema Schema { get; init; } = GraphSchema.Default;
    public Seq<NodeFrame> Frames { get; init; }

    [Description("Corners of the nodes a person placed. The layout places the others and leaves these alone")]
    public HashMap<Key, Vector2> Placed { get; init; }

    [Description("Nodes shown by their title alone, and frames shown in place of their nodes")]
    public HashSet<Key> Collapsed { get; init; }

    private Lookup Held => s_lookups.GetValue(this, static graph => new Lookup(graph));

    // --- [TOPOLOGY]

    public IBidirectionalGraph<Key, SEquatableEdge<Key>> Topology => Held.Topology.Value;

    public bool IsAcyclic => Held.Acyclic.Value;

    public Seq<Seq<Key>> Islands => new UndirectedBidirectionalGraph<Key, SEquatableEdge<Key>>(Topology).Components;

    public Seq<Key> Sources => toSeq(Topology.Vertices.Where(Topology.IsInEdgesEmpty)).Strict();

    public Seq<Key> Sinks => toSeq(Topology.Vertices.Where(Topology.IsOutEdgesEmpty)).Strict();

    public Fin<Seq<Key>> TopologicalOrder() => Topology.SourceFirst(static cycle => Fault.Of(GraphReason.Cycle, cycle));

    public Fin<Seq<Seq<Key>>> Layers() => Topology.Layers(static cycle => Fault.Of(GraphReason.Cycle, cycle));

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

    [Description("Adds a node. At a wire it goes between the two ends and into the frame both are in, at a port it is joined to that")]
    public Fin<Graph> Added(GraphNode node, Option<Key> at = default) {
        Graph grown = this with { Nodes = Nodes.Add(node) };
        return Fault.Unless(FindNode(node.Key).IsNone, GraphReason.Repeated, node.Title).Bind(_ => (at.Bind(FindWire).Map(Between)
            || at.Bind(SlotAt).Map(slot => grown.Joined(slot.Key, node))).IfNone(grown));

        Fin<Graph> Between(Wire wire)
            => (grown with {
                Frames = Frames.Map(frame => frame.Nodes.Exists(wire.From.Node.Equals) && frame.Nodes.Exists(wire.To.Node.Equals)
                    ? frame with { Nodes = frame.Nodes.Add(node.Key) } : frame).Strict(),
            }).Without(wire.Identity).Joined(wire.From, node).Bind(next => next.Joined(wire.To, node));
    }

    private Fin<Graph> Joined(PortKey port, GraphNode node)
        => node.Slots.FoldWhile(Fin.Fail<Graph>(Fault.Of(GraphReason.Mismatch, node.Title)),
            (found, slot) => found | Connected(port, slot.Key), static step => step.State.IsFail);

    [Description("Drops nodes with their wires, wires, and frames, which leave their nodes")]
    public Graph Without(params Seq<Key> keys) {
        HashSet<Key> gone = toHashSet(keys);
        return this with {
            Nodes = Nodes.Filter(node => !gone.Contains(node.Key)).Strict(),
            Wires = Wires.Filter(wire => !gone.Contains(wire.Identity) && !gone.Contains(wire.From.Node) && !gone.Contains(wire.To.Node)).Strict(),
            Frames = Frames.Filter(frame => !gone.Contains(frame.Key))
                .Map(frame => frame.Nodes.Exists(gone.Contains) ? frame with { Nodes = frame.Nodes.Filter(node => !gone.Contains(node)).Strict() } : frame)
                .Filter(static frame => !frame.Nodes.IsEmpty || frame.Bounds.IsSome).Strict(),
            Placed = Placed.RemoveRange(keys),
            Collapsed = Collapsed.Except(gone),
        };
    }

    // --- [ARRANGING]

    [Description("Puts a frame around nodes, taking them out of the frames they were in")]
    public Graph Framed(NodeFrame frame) {
        HashSet<Key> taken = toHashSet(frame.Nodes);
        return this with {
            Frames = Frames.Filter(held => held.Key != frame.Key).Map(held => held with { Nodes = held.Nodes.Filter(node => !taken.Contains(node)).Strict() })
                .Filter(static held => !held.Nodes.IsEmpty || held.Bounds.IsSome).Strict().Add(frame),
        };
    }

    [Description("Collapses nodes and frames, or shows them whole")]
    public Graph Folded(bool collapsed, params Seq<Key> keys) => this with { Collapsed = collapsed ? Collapsed.Union(keys) : Collapsed.Except(keys) };

    [Description("Hands nodes a person placed back to the layout")]
    public Graph Released(params Seq<Key> nodes) => this with { Placed = Placed.RemoveRange(nodes) };
}
