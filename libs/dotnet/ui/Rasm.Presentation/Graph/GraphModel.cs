using System.Numerics;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.Presentation.Controls;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Plotting;

namespace Rasm.Presentation.Graph;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class PortDirection {
    public static readonly PortDirection Input = new(canReceive: true, canEmit: false);
    public static readonly PortDirection Output = new(canReceive: false, canEmit: true);
    public static readonly PortDirection Bidirectional = new(canReceive: true, canEmit: true);

    public bool CanReceive { get; }
    public bool CanEmit { get; }
}

public closed record PortCardinality {
    public bool Allows(int existingCount)
        => this switch {
            Single => existingCount is < 1,
            Unlimited => true,
            Bounded bounded => existingCount < bounded.Max,
        };

    public static Fin<PortCardinality> AtMost(int max)
        => Fault.Unless(max >= 1, PresentationReason.Range, max).Map<PortCardinality>(_ => new Bounded(max));

    public sealed record Single : PortCardinality;

    public sealed record Unlimited : PortCardinality;

    public sealed record Bounded : PortCardinality {
        internal Bounded(int max) => Max = max;

        public int Max { get; }
    }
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

[SmartEnum]
public sealed partial class GraphLod {
    public static readonly GraphLod Minimal = new();
    public static readonly GraphLod Compact = new();
    public static readonly GraphLod Detailed = new();

    public static GraphLod FromCellPixels(float pixels)
        => pixels switch {
            < 18f => Minimal,
            < 48f => Compact,
            _ => Detailed,
        };
}

[SmartEnum]
public sealed partial class SelfLinkPolicy {
    public static readonly SelfLinkPolicy Forbid = new();
    public static readonly SelfLinkPolicy Allow = new();
}

[SmartEnum]
public sealed partial class DuplicateEdgePolicy {
    public static readonly DuplicateEdgePolicy Forbid = new();
    public static readonly DuplicateEdgePolicy AllowDistinctPorts = new();
    public static readonly DuplicateEdgePolicy AllowParallel = new();
}

public closed record GraphFocus {
    public sealed record Node(Key NodeKey) : GraphFocus;

    public sealed record Port(Socket Socket) : GraphFocus;

    public sealed record Wire(Key WireId) : GraphFocus;

    public sealed record Group(Key FrameKey) : GraphFocus;
}

public sealed record GraphSnapshot(long Revision, Seq<GraphNode> Nodes, Seq<Wire> Wires, Seq<NodeFrame> Frames) {
    public Option<GraphNode> FindNode(Key key) => Nodes.Find(node => node.Key == key);

    public Option<(GraphNode Node, Port Port, PortDirection Direction)> FindSocket(Socket socket)
        => from node in FindNode(socket.Node)
           from slot in node.Slots.Find(slot => slot.Port.Key == socket.Port)
           select (node, slot.Port, slot.Direction);

    internal Fin<Wire> RequireWire(Key id) => Wires.Find(wire => wire.Identity == id).ToFin(Fault.Of(PresentationReason.Missing, id));

    internal Seq<Wire> Without(Key id) => Wires.Filter(wire => wire.Identity != id).Strict();

    public Seq<Wire> ConnectedTo(Socket socket) => Wires.Filter(wire => wire.From == socket || wire.To == socket).Strict();

    public Seq<Wire> ConnectedToNode(Key nodeKey) => Wires.Filter(wire => wire.From.Node == nodeKey || wire.To.Node == nodeKey).Strict();
}

public closed record GraphEdit {
    public sealed record Connect(Wire Wire) : GraphEdit;

    public sealed record Disconnect(Key WireId) : GraphEdit;

    public sealed record Reconnect(Key WireId, Option<Socket> From = default, Option<Socket> To = default) : GraphEdit;

    public sealed record MoveRelays(Key WireId, Seq<Vector2> Relays) : GraphEdit;

    public sealed record ToggleNodeCollapse(Key NodeKey, bool Collapsed) : GraphEdit;

    public sealed record ToggleGroupCollapse(Key FrameKey, bool Collapsed) : GraphEdit;
}

public sealed record GraphPolicy {
    public bool Acyclic { get; init; }
    public SelfLinkPolicy SelfLinks { get; init; } = SelfLinkPolicy.Forbid;
    public DuplicateEdgePolicy Duplicates { get; init; } = DuplicateEdgePolicy.AllowDistinctPorts;
    public Func<Port, Port, bool> Accepts { get; init; } = static (output, input) => output.Type.Ordinal == input.Type.Ordinal;

    public Fin<GraphSnapshot> Preflight(GraphSnapshot snapshot, GraphEdit edit)
        => edit switch {
            GraphEdit.Connect connect => ValidatedWire(snapshot, snapshot.Wires, connect.Wire),
            GraphEdit.Disconnect disconnect => snapshot.RequireWire(disconnect.WireId)
                .Map(_ => snapshot with { Wires = snapshot.Without(disconnect.WireId) }),
            GraphEdit.Reconnect reconnect => snapshot.RequireWire(reconnect.WireId)
                .Bind(wire => ValidatedWire(snapshot, snapshot.Without(reconnect.WireId),
                    wire with { From = reconnect.From.IfNone(wire.From), To = reconnect.To.IfNone(wire.To) })),
            GraphEdit.MoveRelays move => from _ in snapshot.RequireWire(move.WireId)
                                         from valid in Fault.Unless(move.Relays.ForAll(Figure.Placeable), PresentationReason.Range, move.Relays.Count)
                                         select snapshot with {
                                             Wires = snapshot.Wires.Map(wire => wire.Identity == move.WireId ? wire with { Relays = move.Relays.Strict() } : wire).Strict(),
                                         },
            GraphEdit.ToggleNodeCollapse collapse => snapshot.FindNode(collapse.NodeKey)
                .ToFin(Fault.Of(PresentationReason.Missing, collapse.NodeKey))
                .Map(_ => snapshot with {
                    Nodes = snapshot.Nodes.Map(node => node.Key == collapse.NodeKey ? node with { Collapsed = collapse.Collapsed } : node).Strict(),
                }),
            GraphEdit.ToggleGroupCollapse collapse => snapshot.Frames.Find(frame => frame.Key == collapse.FrameKey)
                .ToFin(Fault.Of(PresentationReason.Missing, collapse.FrameKey))
                .Map(_ => snapshot with {
                    Frames = snapshot.Frames.Map(frame => frame.Key == collapse.FrameKey ? frame with { Collapsed = collapse.Collapsed } : frame).Strict(),
                }),
        };

    public Fin<GraphSnapshot> Apply(GraphSnapshot current, long expectedRevision, GraphEdit edit)
        => Fault.Unless(current.Revision == expectedRevision, PresentationReason.Order, (current.Revision, expectedRevision))
            .Bind(_ => Preflight(current, edit))
            .Map(next => next with { Revision = current.Revision + 1L });

    private Fin<GraphSnapshot> ValidatedWire(GraphSnapshot snapshot, Seq<Wire> existing, Wire candidate)
        => from source in snapshot.FindSocket(candidate.From).ToFin(Fault.Of(PresentationReason.Missing, candidate.From))
           from target in snapshot.FindSocket(candidate.To).ToFin(Fault.Of(PresentationReason.Missing, candidate.To))
           from fit in Fault.Unless(source.Direction.CanEmit && target.Direction.CanReceive && Accepts(source.Port, target.Port)
               && (SelfLinks == SelfLinkPolicy.Allow || candidate.From.Node != candidate.To.Node), PresentationReason.Unfit, candidate)
           let id = candidate.Identity
           from unique in Fault.Unless(!existing.Exists(wire => wire.Identity == id), PresentationReason.Repeated, id)
           from distinct in Fault.Unless(Duplicates.Switch(
               (existing, candidate),
               forbid: static pair => !pair.existing.Exists(wire => wire.From.Node == pair.candidate.From.Node && wire.To.Node == pair.candidate.To.Node),
               allowDistinctPorts: static pair => !pair.existing.Exists(wire => wire.From == pair.candidate.From && wire.To == pair.candidate.To),
               allowParallel: static _ => true), PresentationReason.Repeated, candidate)
           let inputs = target.Port.EffectiveCardinality
           let retained = inputs switch {
               PortCardinality.Single => existing.Filter(wire => wire.To != candidate.To).Strict(),
               PortCardinality.Unlimited or PortCardinality.Bounded => existing,
           }
           from output in Fault.Unless(source.Port.EffectiveCardinality.Allows(retained.Count(wire => wire.From == candidate.From)), PresentationReason.Range, candidate.From)
           from input in Fault.Unless(inputs.Allows(retained.Count(wire => wire.To == candidate.To)), PresentationReason.Range, candidate.To)
           let wires = retained.Add(candidate)
           from ordered in Fault.Unless(!Acyclic || IsAcyclic(snapshot.Nodes, wires), PresentationReason.Order, candidate)
           select snapshot with { Wires = wires };

    public static bool IsAcyclic(Seq<GraphNode> nodes, Seq<Wire> wires) {
        HashSet<Key> vertices = toHashSet(nodes.Map(static node => node.Key));
        return wires.Filter(wire => vertices.Contains(wire.From.Node) && vertices.Contains(wire.To.Node))
            .Map(static wire => new SEquatableEdge<Key>(wire.From.Node, wire.To.Node))
            .IsDirectedAcyclicGraph<Key, SEquatableEdge<Key>>();
    }
}
