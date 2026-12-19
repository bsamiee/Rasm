using System.Numerics;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;

namespace Rasm.UI.Graph;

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
            Single => existingCount < 1,
            Unlimited => true,
            Bounded bounded => existingCount < bounded.Max,
        };

    public static Fin<PortCardinality> AtMost(int max)
        => Fault.Unless(max >= 1, UIReason.Range, max).Map(_ => (PortCardinality)new Bounded(max));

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
        => Switch(
            (Flow: flow, Output: output),
            auto: static held => held.Flow.With(Vector2.Zero, held.Output ? 1f : -1f),
            leading: static _ => -Vector2.UnitX,
            trailing: static _ => Vector2.UnitX,
            top: static _ => -Vector2.UnitY,
            bottom: static _ => Vector2.UnitY);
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
           from found in node.Inputs.Find(port => port.Key == socket.Port).Map(port => (node, port, port.Direction.IfNone(PortDirection.Input)))
               || node.Outputs.Find(port => port.Key == socket.Port).Map(port => (node, port, port.Direction.IfNone(PortDirection.Output)))
           select found;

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
            GraphEdit.Disconnect disconnect => snapshot.Wires.Find(wire => wire.Identity == disconnect.WireId)
                .ToFin(Fault.Of(UIReason.Missing, disconnect.WireId))
                .Map(_ => snapshot with { Wires = snapshot.Wires.Filter(wire => wire.Identity != disconnect.WireId).Strict() }),
            GraphEdit.Reconnect reconnect => snapshot.Wires.Find(wire => wire.Identity == reconnect.WireId)
                .ToFin(Fault.Of(UIReason.Missing, reconnect.WireId))
                .Bind(existing => ValidatedWire(
                    snapshot,
                    snapshot.Wires.Filter(wire => wire.Identity != reconnect.WireId).Strict(),
                    existing with { From = reconnect.From.IfNone(existing.From), To = reconnect.To.IfNone(existing.To) })),
            GraphEdit.MoveRelays move => from _ in snapshot.Wires.Find(wire => wire.Identity == move.WireId).ToFin(Fault.Of(UIReason.Missing, move.WireId))
                                         from valid in Fault.Unless(move.Relays.ForAll(Figure.Placeable), UIReason.Range, move.Relays.Count)
                                         select snapshot with {
                                             Wires = snapshot.Wires.Map(wire => wire.Identity == move.WireId ? wire with { Relays = move.Relays.Strict() } : wire).Strict(),
                                         },
            GraphEdit.ToggleNodeCollapse collapse => snapshot.FindNode(collapse.NodeKey)
                .ToFin(Fault.Of(UIReason.Missing, collapse.NodeKey))
                .Map(_ => snapshot with {
                    Nodes = snapshot.Nodes.Map(node => node.Key == collapse.NodeKey ? node with { Collapsed = collapse.Collapsed } : node).Strict(),
                }),
            GraphEdit.ToggleGroupCollapse collapse => snapshot.Frames.Find(frame => frame.Key == collapse.FrameKey)
                .ToFin(Fault.Of(UIReason.Missing, collapse.FrameKey))
                .Map(_ => snapshot with {
                    Frames = snapshot.Frames.Map(frame => frame.Key == collapse.FrameKey ? frame with { Collapsed = collapse.Collapsed } : frame).Strict(),
                }),
        };

    public Fin<GraphSnapshot> Apply(GraphSnapshot current, long expectedRevision, GraphEdit edit)
        => Fault.Unless(current.Revision == expectedRevision, UIReason.Order, (current.Revision, expectedRevision))
            .Bind(_ => Preflight(current, edit))
            .Map(next => next with { Revision = current.Revision + 1L });

    private Fin<GraphSnapshot> ValidatedWire(GraphSnapshot snapshot, Seq<Wire> existing, Wire candidate) {
        return from fromHeld in snapshot.FindSocket(candidate.From).ToFin(Fault.Of(UIReason.Missing, candidate.From))
               from toHeld in snapshot.FindSocket(candidate.To).ToFin(Fault.Of(UIReason.Missing, candidate.To))
               from directed in Fault.Unless(fromHeld.Direction.CanEmit && toHeld.Direction.CanReceive, UIReason.Unfit, candidate)
               from compatible in Fault.Unless(Accepts(fromHeld.Port, toHeld.Port), UIReason.Unfit, candidate)
               from selfOk in Fault.Unless(SelfLinks == SelfLinkPolicy.Allow || candidate.From.Node != candidate.To.Node, UIReason.Unfit, candidate)
               from uniqueId in Fault.Unless(!existing.Exists(wire => wire.Identity == candidate.Identity), UIReason.Repeated, candidate.Identity)
               from dupOk in Fault.Unless(Duplicates.Switch(
                   (Existing: existing, Wire: candidate),
                   forbid: static held => !held.Existing.Exists(wire => wire.From.Node == held.Wire.From.Node && wire.To.Node == held.Wire.To.Node),
                   allowDistinctPorts: static held => !held.Existing.Exists(wire => wire.From == held.Wire.From && wire.To == held.Wire.To),
                   allowParallel: static _ => true), UIReason.Repeated, candidate)
               let retained = toHeld.Port.EffectiveCardinality switch {
                   PortCardinality.Single => existing.Filter(wire => wire.To != candidate.To).Strict(),
                   PortCardinality.Unlimited or PortCardinality.Bounded => existing,
               }
               from outCap in Fault.Unless(fromHeld.Port.EffectiveCardinality.Allows(retained.Count(wire => wire.From == candidate.From)), UIReason.Range, candidate.From)
               from inCap in Fault.Unless(toHeld.Port.EffectiveCardinality.Allows(retained.Count(wire => wire.To == candidate.To)), UIReason.Range, candidate.To)
               let nextWires = retained.Add(candidate)
               from acyclicOk in Fault.Unless(!Acyclic || IsAcyclic(snapshot.Nodes, nextWires), UIReason.Order, candidate)
               select snapshot with { Wires = nextWires };
    }

    public static bool IsAcyclic(Seq<GraphNode> nodes, Seq<Wire> wires) {
        AdjacencyGraph<Key, SEquatableEdge<Key>> graph = new(allowParallelEdges: true);
        nodes.Iter(node => _ = graph.AddVertex(node.Key));
        wires.Iter(wire => {
            if (graph.ContainsVertex(wire.From.Node) && graph.ContainsVertex(wire.To.Node))
                _ = graph.AddEdge(new SEquatableEdge<Key>(wire.From.Node, wire.To.Node));
        });
        return graph.IsDirectedAcyclicGraph();
    }
}
