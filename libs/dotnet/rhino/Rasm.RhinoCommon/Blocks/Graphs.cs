using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Algorithms.Condensation;
using QuikGraph.Algorithms.TopologicalSort;
using Rasm.RhinoCommon.Persistence;
using Rasm.Telemetry;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Blocks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MemberReference(Guid Container, Guid Member, Guid Definition);

public sealed record DefinitionGraph {

    // --- [STATE]

    private DefinitionGraph(ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> nesting, HashMap<Guid, Seq<Guid>> placements, HashMap<Guid, string> emptyLinked, Seq<MemberReference> dangling)
        => (Nesting, Placements, EmptyLinked, Dangling) = (nesting, placements, emptyLinked, dangling);

    public ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> Nesting { get; }

    public HashMap<Guid, Seq<Guid>> Placements { get; }

    public HashMap<Guid, string> EmptyLinked { get; }

    public Seq<MemberReference> Dangling { get; }

    public IMutableBidirectionalGraph<AdjacencyGraph<Guid, SEquatableEdge<Guid>>, CondensedEdge<Guid, SEquatableEdge<Guid>, AdjacencyGraph<Guid, SEquatableEdge<Guid>>>> Components => Nesting.Condensed;

    // --- [ORDER]

    public Seq<Guid> Removable(HashSet<Guid> stale, HashSet<Guid> rewritten) {
        IMutableBidirectionalGraph<AdjacencyGraph<Guid, SEquatableEdge<Guid>>, CondensedEdge<Guid, SEquatableEdge<Guid>, AdjacencyGraph<Guid, SEquatableEdge<Guid>>>> components = Components;
        return toSeq(components.SourceFirstBidirectionalTopologicalSort(TopologicalSortDirection.Backward)).Fold(
            (Components: HashSet<AdjacencyGraph<Guid, SEquatableEdge<Guid>>>(), Vertices: Seq<Guid>()), (removable, component) =>
                component.Vertices.All(id => stale.Contains(id) && !Placements.ContainsKey(id))
                && components.OutEdges(component).All(edge => removable.Components.Contains(edge.Target) || edge.Target.Vertices.All(rewritten.Contains))
                    ? (removable.Components.Add(component), removable.Vertices + toSeq(component.Vertices))
                    : removable).Vertices;
    }

    // --- [SOURCES]

    public static IO<DefinitionGraph> Read(RhinoDoc doc)
        => from definitions in IO.lift(() => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)))
           let known = toHashSet(definitions.Map(static definition => definition.Id))
           let members = (from definition in definitions
                          from member in Conversions.Rows(definition.GetObjects())
                          from placed in (member is InstanceObject ? Optional(member.Geometry as InstanceReferenceGeometry) : None).ToSeq()
                          select new MemberReference(definition.Id, member.Id, placed.ParentIdefId)).ToLookup(member => known.Contains(member.Definition))
           select Of(
               definitions.Map(static definition => definition.Id).Strict(),
               toSeq(members[true]),
               toHashMap(definitions.Map(static definition => (definition.Id, Placed: Conversions.Rows(definition.GetReferences(wheretoLook: 0)).Map(static instance => instance.Id).Strict()))
                   .Filter(static row => !row.Placed.IsEmpty)),
               toHashMap(definitions.Filter(static definition => definition.IsLinkedType && definition.ObjectCount is 0)
                   .Choose(static definition => Conversions.Present(definition.SourceArchive).Map(path => (definition.Id, path)))),
               toSeq(members[false]));

    public static DefinitionGraph Of(ArchiveGraph archive) {
        ILookup<RelationKind, ComponentRelation> relations = archive.Components.Edges.ToLookup(static edge => edge.Kind);
        ILookup<Guid, Guid> containers = relations[RelationKind.MemberOf].ToLookup(static edge => edge.Source.Id, static edge => edge.Target.Id);
        ILookup<bool, ComponentRelation> instances = relations[RelationKind.InstanceOf].ToLookup(instance => containers.Contains(instance.Source.Id));
        HashSet<Guid> filled = toHashSet(relations[RelationKind.MemberOf].Select(static edge => edge.Target.Id));
        return Of(
            toSeq(archive.Components.Vertices).Filter(static vertex => vertex.Type is ModelComponentType.InstanceDefinition).Map(static vertex => vertex.Id).Strict(),
            toSeq(from instance in instances[true]
                  from container in containers[instance.Source.Id]
                  select new MemberReference(container, instance.Source.Id, instance.Target.Id)),
            toHashMap(instances[false].GroupBy(static instance => instance.Target.Id, static instance => instance.Source.Id).Select(static placed => (placed.Key, toSeq(placed).Strict()))),
            archive.Sources.Filter((id, _) => !filled.Contains(id)),
            from link in archive.Dangling
            where link.Kind == RelationKind.InstanceOf
            from container in toSeq(containers[link.Source])
            from definition in link.Reference.ToOption().ToSeq()
            select new MemberReference(container, link.Source, definition));
    }

    private static DefinitionGraph Of(Seq<Guid> definitions, Seq<MemberReference> nested, HashMap<Guid, Seq<Guid>> placements, HashMap<Guid, string> emptyLinked, Seq<MemberReference> dangling) {
        ILookup<Guid, SEquatableEdge<Guid>> outEdges = nested.ToLookup(static member => member.Definition, static member => new SEquatableEdge<Guid>(member.Definition, member.Container));
        return new(definitions.ToBidirectionalGraph(vertex => outEdges[vertex], allowParallelEdges: false).ToArrayBidirectionalGraph(), placements, emptyLinked, dangling.Strict());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Graphs {

    // --- [CONDENSATION]

    extension<TVertex, TEdge>(IVertexAndEdgeListGraph<TVertex, TEdge> graph) where TEdge : IEdge<TVertex> {
        public IMutableBidirectionalGraph<AdjacencyGraph<TVertex, TEdge>, CondensedEdge<TVertex, TEdge, AdjacencyGraph<TVertex, TEdge>>> Condensed
            => graph.CondensateStronglyConnected<TVertex, TEdge, AdjacencyGraph<TVertex, TEdge>>();
    }

    // --- [ORDER]

    extension<TVertex, TEdge>(IBidirectionalGraph<AdjacencyGraph<TVertex, TEdge>, CondensedEdge<TVertex, TEdge, AdjacencyGraph<TVertex, TEdge>>> components) where TEdge : IEdge<TVertex> {
        public Seq<Seq<TVertex>> Cycles
            => toSeq(components.Vertices).Filter(static component => component.EdgeCount > 0).Map(static component => toSeq(component.Vertices).Strict()).Strict();

        public Fin<Seq<TVertex>> SourceFirst
            => components.Cycles switch {
                { IsEmpty: true } => toSeq(components.SourceFirstBidirectionalTopologicalSort()).Bind(static component => toSeq(component.Vertices)).Strict(),
                var cycles => Error.Many(cycles.Map(static cycle => (Error)Fault.Of(RhinoReason.Repeated, cycle))),
            };
    }

    // --- [REACH]

    public static IO<(ArrayBidirectionalGraph<TVertex, TEdge> Graph, HashMap<TVertex, Fin<TRead>> Readings)> Reached<TVertex, TRead, TEdge>(
        TVertex root, Func<TVertex, IO<TRead>> read, Func<TRead, Seq<TEdge>> edges) where TVertex : notnull where TEdge : IEdge<TVertex>
        => from first in read(root)
           from walked in Monad.recur(
               new Reach<TVertex, TRead, TEdge>([], [], []).Visited(root, first, edges),
               state => state.Pending.TryDequeue() switch {
                   var (rest, next) => next.Match(
                       Some: vertex => state.Visits.ContainsKey(vertex)
                           ? IO.pure(Next.Loop<Reach<TVertex, TRead, TEdge>, Reach<TVertex, TRead, TEdge>>(state with { Pending = rest }))
                           : (read(vertex).Map(Fin.Succ) | @catch(static error => error.IsExpected && !error.IsCancellation, static error => IO.pure(Fin.Fail<TRead>(error))))
                               .Map(reading => Next.Loop<Reach<TVertex, TRead, TEdge>, Reach<TVertex, TRead, TEdge>>((state with { Pending = rest }).Visited(vertex, reading, edges))),
                       None: () => IO.pure(Next.Done<Reach<TVertex, TRead, TEdge>, Reach<TVertex, TRead, TEdge>>(state))),
               }).As()
           select (walked.Order.ToBidirectionalGraph(
                   vertex => walked.Visits[vertex].Edges.Filter(edge => System.Collections.Generic.EqualityComparer<TVertex>.Default.Equals(edge.Source, vertex) || walked.Visits[edge.Source].Reading.IsFail),
                   allowParallelEdges: true).ToArrayBidirectionalGraph(),
               walked.Visits.Map(static visit => visit.Reading));

    private sealed record Reach<TVertex, TRead, TEdge>(Que<TVertex> Pending, Seq<TVertex> Order, HashMap<TVertex, (Fin<TRead> Reading, Seq<TEdge> Edges)> Visits)
        where TVertex : notnull where TEdge : IEdge<TVertex> {
        public Reach<TVertex, TRead, TEdge> Visited(TVertex vertex, Fin<TRead> reading, Func<TRead, Seq<TEdge>> edges) {
            Seq<TEdge> incident = reading.ToSeq().Bind(edges).Strict();
            return new(
                incident.Fold(Pending, (queue, edge) => queue.Enqueue(System.Collections.Generic.EqualityComparer<TVertex>.Default.Equals(edge.Source, vertex) ? edge.Target : edge.Source)),
                Order.Add(vertex),
                Visits.Add(vertex, (reading, incident)));
        }
    }
}
