using System.Numerics;
using QuikGraph.Algorithms;
using Rasm.Skia.Editing;
using Rasm.Skia.Plotting;

namespace Rasm.Skia.Graph;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class DuplicateEdgePolicy {
    public static readonly DuplicateEdgePolicy Forbid = new();
    public static readonly DuplicateEdgePolicy AllowDistinctPorts = new();
    public static readonly DuplicateEdgePolicy AllowParallel = new();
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
    public bool AllowSelfLinks { get; init; }
    public DuplicateEdgePolicy Duplicates { get; init; } = DuplicateEdgePolicy.AllowDistinctPorts;
    public Func<Port, Port, bool> Accepts { get; init; } = static (output, input) => output.Type.Ordinal == input.Type.Ordinal;

    public Fin<GraphSnapshot> Preflight(GraphSnapshot snapshot, GraphEdit edit)
        => edit switch {
            GraphEdit.Connect connect => ValidatedWire(snapshot, snapshot.Wires, connect.Wire, replaced: false),
            GraphEdit.Disconnect disconnect => snapshot.RequireWire(disconnect.WireId)
                .Map(_ => snapshot with { Wires = snapshot.Without(disconnect.WireId) }),
            GraphEdit.Reconnect reconnect => snapshot.RequireWire(reconnect.WireId)
                .Bind(wire => ValidatedWire(snapshot, snapshot.Without(reconnect.WireId),
                    wire with { Id = reconnect.WireId, From = reconnect.From.IfNone(wire.From), To = reconnect.To.IfNone(wire.To) },
                    replaced: true)),
            GraphEdit.MoveRelays move => from _ in snapshot.RequireWire(move.WireId)
                                         from valid in Fault.Unless(move.Relays.ForAll(Figure.Placeable), SkiaReason.Range, move.Relays.Count)
                                         select snapshot with {
                                             Wires = snapshot.Wires.Map(wire => wire.Identity == move.WireId ? wire with { Relays = move.Relays.Strict() } : wire).Strict(),
                                         },
            GraphEdit.ToggleNodeCollapse collapse => snapshot.FindNode(collapse.NodeKey)
                .ToFin(Fault.Of(SkiaReason.Missing, collapse.NodeKey))
                .Map(_ => snapshot with {
                    Nodes = snapshot.Nodes.Map(node => node.Key == collapse.NodeKey ? node with { Collapsed = collapse.Collapsed } : node).Strict(),
                }),
            GraphEdit.ToggleGroupCollapse collapse => snapshot.FindFrame(collapse.FrameKey)
                .ToFin(Fault.Of(SkiaReason.Missing, collapse.FrameKey))
                .Map(_ => snapshot with {
                    Frames = snapshot.Frames.Map(frame => frame.Key == collapse.FrameKey ? frame with { Collapsed = collapse.Collapsed } : frame).Strict(),
                }),
        };

    public Fin<GraphSnapshot> Apply(GraphSnapshot current, long expectedRevision, GraphEdit edit)
        => Fault.Unless(current.Revision == expectedRevision, SkiaReason.Order, (current.Revision, expectedRevision))
            .Bind(_ => Preflight(current, edit))
            .Map(next => next with { Revision = current.Revision + 1L });

    private Fin<GraphSnapshot> ValidatedWire(GraphSnapshot snapshot, Seq<Wire> existing, Wire raw, bool replaced) {
        Key original = raw.Identity;
        Wire candidate = Duplicates == DuplicateEdgePolicy.AllowParallel && raw.Id.IsNone && snapshot.FindWire(original).IsSome
            ? raw with {
                Id = toSeq(Enumerable.Range(0, existing.Count + 1)).Map(index => new Key.Ordinal((uint)index).Under(original))
                    .Find(key => snapshot.FindWire(key).IsNone),
            }
            : raw;
        return from source in snapshot.FindSocket(candidate.From).ToFin(Fault.Of(SkiaReason.Missing, candidate.From))
               from target in snapshot.FindSocket(candidate.To).ToFin(Fault.Of(SkiaReason.Missing, candidate.To))
               from fit in Fault.Unless(source.Direction.CanEmit && target.Direction.CanReceive && Accepts(source.Port, target.Port)
                   && (AllowSelfLinks || candidate.From.Node != candidate.To.Node), SkiaReason.Unfit, candidate)
               let id = candidate.Identity
               from unique in Fault.Unless(!existing.Exists(wire => wire.Identity == id), SkiaReason.Repeated, id)
               from distinct in Fault.Unless(Duplicates.Switch(
                   (existing, candidate),
                   forbid: static pair => !pair.existing.Exists(wire => wire.From.Node == pair.candidate.From.Node && wire.To.Node == pair.candidate.To.Node),
                   allowDistinctPorts: static pair => !pair.existing.Exists(wire => wire.From == pair.candidate.From && wire.To == pair.candidate.To),
                   allowParallel: static _ => true), SkiaReason.Repeated, candidate)
               let inputs = target.Port.Cardinality
               let retained = inputs switch {
                   PortCardinality.Single => existing.Filter(wire => wire.To != candidate.To).Strict(),
                   PortCardinality.Unlimited or PortCardinality.Bounded => existing,
               }
               from output in Fault.Unless(source.Port.Cardinality.Allows(retained.Count(wire => wire.From == candidate.From)), SkiaReason.Range, candidate.From)
               from input in Fault.Unless(inputs.Allows(retained.Count(wire => wire.To == candidate.To)), SkiaReason.Range, candidate.To)
               let wires = retained.Add(candidate)
               let preservesOrder = !Acyclic || (candidate.From.Node != candidate.To.Node && (
                   !replaced && retained.Count == existing.Count && snapshot.IsAcyclic
                       ? snapshot.ShortestPath(candidate.To.Node, candidate.From.Node, CancellationToken.None).IsNone
                       : IsAcyclic(snapshot.Nodes, wires)))
               from ordered in Fault.Unless(preservesOrder, SkiaReason.Order, candidate)
               select snapshot with { Wires = wires };
    }

    public static bool IsAcyclic(Seq<GraphNode> nodes, Seq<Wire> wires)
        => GraphSnapshot.ProjectGraph(nodes, wires).IsDirectedAcyclicGraph();
}
