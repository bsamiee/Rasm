using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Algorithms.Condensation;
using Rasm.RhinoCommon.Persistence;
using Rasm.Telemetry;
using Rasm.Traversals;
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

    // --- [ORDER]

    public Seq<Guid> Removable(HashSet<Guid> stale, HashSet<Guid> rewritten)
        => Nesting.Components.Rev().Fold((Clear: HashSet<Guid>(), Removed: Seq<Guid>()), (held, component) => {
            HashSet<Guid> reached = held.Clear.AddRange(component);
            bool removed = component.ForAll(id => stale.Contains(id) && !Placements.ContainsKey(id) && Nesting.OutEdges(id).All(edge => reached.Contains(edge.Target)));
            return (removed || component.ForAll(rewritten.Contains) ? reached : held.Clear, removed ? held.Removed + component : held.Removed);
        }).Removed;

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

    // --- [COMPONENTS]

    extension<TVertex, TEdge>(IVertexAndEdgeListGraph<TVertex, TEdge> graph) where TVertex : notnull where TEdge : IEdge<TVertex> {
        public IMutableBidirectionalGraph<AdjacencyGraph<TVertex, TEdge>, CondensedEdge<TVertex, TEdge, AdjacencyGraph<TVertex, TEdge>>> Condensed
            => graph.CondensateStronglyConnected<TVertex, TEdge, AdjacencyGraph<TVertex, TEdge>>();

        public Seq<Seq<TVertex>> Components {
            get {
                System.Collections.Generic.Dictionary<TVertex, int> found = [with(graph.VertexCount)];
                _ = graph.StronglyConnectedComponents(found);
                return toSeq(found.GroupBy(static row => row.Value, static row => row.Key).OrderByDescending(static component => component.Key)).Map(static component => toSeq(component).Strict()).Strict();
            }
        }

        public Seq<Seq<TVertex>> Cycles => graph.Components.Filter(component => component.Count > 1 || graph.ContainsEdge(component[0], component[0])).Strict();

        public Fin<Seq<TVertex>> SourceFirst
            => graph.Cycles is { IsEmpty: false } cycles
                ? Error.Many(cycles.Map(static cycle => (Error)Fault.Of(RhinoReason.Repeated, cycle)))
                : toSeq(graph.TopologicalSort()).Strict();
    }

    // --- [REACH]

    public static IO<(ArrayBidirectionalGraph<TVertex, TEdge> Graph, HashMap<TVertex, Fin<TRead>> Readings)> Reached<TVertex, TRead, TEdge>(
        TVertex root, Func<TVertex, IO<TRead>> read, Func<TRead, Seq<TEdge>> edges) where TVertex : notnull where TEdge : IEdge<TVertex>
        => from first in read(root)
           from walked in Monad.recur(
               new Reach<TVertex, TRead, TEdge>([], [], []).Joined([(root, first)], edges),
               state => state.Frontier.IsEmpty
                   ? IO.pure(Next.Done<Reach<TVertex, TRead, TEdge>, Reach<TVertex, TRead, TEdge>>(state))
                   : state.Frontier.MapM(vertex => (read(vertex).Map(Fin.Succ) | @catch(static error => error.IsExpected && !error.IsCancellation, static error => IO.pure(Fin.Fail<TRead>(error))))
                       .Map(reading => (vertex, reading))).Map(layer => Next.Loop<Reach<TVertex, TRead, TEdge>, Reach<TVertex, TRead, TEdge>>(state.Joined(layer, edges)))).As()
           select (walked.Order.ToBidirectionalGraph(
                   vertex => walked.Visits[vertex].Edges.Filter(edge => walked.Visits[edge.Source].Reading.IsFail || edge.Source.Equals(vertex)),
                   allowParallelEdges: true).ToArrayBidirectionalGraph(),
               walked.Visits.Map(static visit => visit.Reading));

    private sealed record Reach<TVertex, TRead, TEdge>(Seq<TVertex> Order, HashMap<TVertex, (Fin<TRead> Reading, Seq<TEdge> Edges)> Visits, Seq<TVertex> Frontier)
        where TVertex : notnull where TEdge : IEdge<TVertex> {
        public Reach<TVertex, TRead, TEdge> Joined(Seq<(TVertex Vertex, Fin<TRead> Reading)> layer, Func<TRead, Seq<TEdge>> edges) {
            Seq<(TVertex Vertex, (Fin<TRead> Reading, Seq<TEdge> Edges) Visit)> visited = layer.Map(row => (row.Vertex, (row.Reading, row.Reading.ToSeq().Bind(edges).Strict()))).Strict();
            HashMap<TVertex, (Fin<TRead> Reading, Seq<TEdge> Edges)> visits = Visits.AddRange(visited);
            return new(
                Order + visited.Map(static row => row.Vertex),
                visits,
                visited.Bind(static row => row.Visit.Edges.Map(edge => edge.GetOtherVertex(row.Vertex))).Filter(vertex => !visits.ContainsKey(vertex)).Distinct().Strict());
        }
    }
}
