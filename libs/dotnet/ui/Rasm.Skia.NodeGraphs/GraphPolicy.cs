using Rasm.Editing;
using Rasm.Traversals;

namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ParallelWires {
    public static readonly ParallelWires Forbidden = new();
    public static readonly ParallelWires DistinctPorts = new();
    public static readonly ParallelWires Allowed = new();
}

public sealed record GraphPolicy {
    public bool Acyclic { get; init; }
    public bool AllowSelfLinks { get; init; }
    public ParallelWires Parallel { get; init; } = ParallelWires.DistinctPorts;
    public Func<Port, Port, bool> Accepts { get; init; } = static (output, input) => output.Type.Key == input.Type.Key;

    public Fin<Graph> Connected(Graph graph, Wire wire, Option<Key> replacing = default)
        => from kept in replacing.Match<Fin<Graph>>(Some: graph.Disconnected, None: () => graph)
           let existing = kept.Wires
           let stated = replacing.Map(id => wire with { Id = Some(id) }).IfNone(wire)
           let candidate = Parallel == ParallelWires.Allowed && stated.Id.IsNone && graph.FindWire(stated.Identity).IsSome
               ? stated with {
                   Id = toSeq(Enumerable.Range(0, existing.Count + 1)).Map(index => new Key.Ordinal((uint)index).Under(stated.Identity))
                       .Find(key => graph.FindWire(key).IsNone),
               }
               : stated
           from source in graph.FindSocket(candidate.From).ToFin(Fault.Of(GraphReason.Missing, candidate.From))
           from target in graph.FindSocket(candidate.To).ToFin(Fault.Of(GraphReason.Missing, candidate.To))
           from fit in Fault.Unless(source.Direction.CanEmit && target.Direction.CanReceive && Accepts(source.Port, target.Port)
               && (AllowSelfLinks || candidate.From.Node != candidate.To.Node), GraphReason.Unfit, candidate)
           from unique in Fault.Unless(!existing.Exists(held => held.Identity == candidate.Identity), GraphReason.Repeated, candidate.Identity)
           from distinct in Fault.Unless(Parallel.Switch(
               (existing, candidate),
               forbidden: static pair => !pair.existing.Exists(held => held.From.Node == pair.candidate.From.Node && held.To.Node == pair.candidate.To.Node),
               distinctPorts: static pair => !pair.existing.Exists(held => held.From == pair.candidate.From && held.To == pair.candidate.To),
               allowed: static _ => true), GraphReason.Repeated, candidate)
           let retained = target.Port.Limit == Some(1) ? existing.Filter(held => held.To != candidate.To).Strict() : existing
           from output in Fault.Unless(source.Port.Accepts(retained.Count(held => held.From == candidate.From)), GraphReason.Range, candidate.From)
           from input in Fault.Unless(target.Port.Accepts(retained.Count(held => held.To == candidate.To)), GraphReason.Range, candidate.To)
           let next = graph with { Wires = retained.Add(candidate) }
           let ordered = !Acyclic || (candidate.From.Node != candidate.To.Node && (
               replacing.IsNone && retained.Count == existing.Count && graph.IsAcyclic
                   ? graph.Topology.ShortestPath(candidate.To.Node, candidate.From.Node, cancellationToken: CancellationToken.None).IsNone
                   : next.IsAcyclic))
           from acyclic in Fault.Unless(ordered, GraphReason.Order, candidate)
           select next;
}
