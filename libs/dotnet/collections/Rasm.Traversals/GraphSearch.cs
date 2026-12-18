using System.Collections.Generic;
using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Algorithms.Observers;
using QuikGraph.Algorithms.Search;
using QuikGraph.Algorithms.ShortestPath;

namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GraphSearch {

    // --- [DIRECTED]

    extension<TVertex, TEdge>(IVertexListGraph<TVertex, TEdge> graph) where TVertex : notnull where TEdge : IEdge<TVertex> {
        public (Seq<Seq<TVertex>> All, Seq<Seq<TVertex>> Cyclic) Components {
            get {
                Dictionary<TVertex, int> labels = new(graph.VertexCount);
                Seq<Seq<TVertex>> all = Partitioned(graph.Vertices, graph.StronglyConnectedComponents(labels), vertex => labels[vertex]).Rev().Strict();
                return (all, all.Filter(component => component switch { [] => false, [var single] => graph.ContainsEdge(single, single), _ => true }).Strict());
            }
        }

        public Seq<Seq<TEdge>> Cycles(CancellationToken cancellationToken = default) {
            cancellationToken.ThrowIfCancellationRequested();
            return graph.Components.Cyclic.Choose(component => component.Head.Bind(origin => graph.ShortestCycle(origin, cancellationToken))).Strict();
        }

        public Option<Seq<TEdge>> ShortestCycle(TVertex origin, CancellationToken cancellationToken = default) {
            cancellationToken.ThrowIfCancellationRequested();
            return graph.ContainsVertex(origin) switch {
                false => None,
                true when graph.TryGetEdge(origin, origin, out TEdge loop) => Some(Seq(loop)),
                true => SearchCycle(),
            };

            Option<Seq<TEdge>> SearchCycle() {
                BreadthFirstSearchAlgorithm<TVertex, TEdge> search = new(
                    graph, new QuikGraph.Collections.Queue<TVertex>(), new Dictionary<TVertex, GraphColor>(graph.VertexCount));
                VertexPredecessorRecorderObserver<TVertex, TEdge> predecessors = new();
                Dictionary<TVertex, double> hops = new(graph.VertexCount) { [origin] = 0d };
                VertexDistanceRecorderObserver<TVertex, TEdge> distances = new(static _ => 1d, DistanceRelaxers.ShortestDistance, hops);
                using IDisposable predecessorObservation = predecessors.Attach(search);
                using IDisposable distanceObservation = distances.Attach(search);
                using CancellationTokenRegistration registration = cancellationToken.Register(search.Abort);
                VertexAction<TVertex> stop = AbortAt(search, origin, cancellationToken);
                search.ExamineEdge += edge => stop(edge.Target);
                search.Compute(origin);
                cancellationToken.ThrowIfCancellationRequested();
                return hops.Aggregate(Option<(double Distance, TEdge Closing)>.None, (best, entry)
                    => best.Exists(held => held.Distance <= entry.Value) || !graph.TryGetEdge(entry.Key, origin, out TEdge closing)
                        ? best
                        : Some((Distance: entry.Value, Closing: closing)))
                    .Bind(found => predecessors.TryGetPath(found.Closing.Source, out IEnumerable<TEdge> path) ? Some(toSeq(path).Add(found.Closing).Strict()) : None);
            }
        }

        public Fin<Seq<TVertex>> SourceFirst(Func<Seq<TVertex>, Error> cyclic)
            => graph.VertexCount is 0
                ? Seq<TVertex>()
                : Try.lift(() => toSeq(graph.TopologicalSort()).Strict()).Run()
                    .MapFail(error => error.HasException<NonAcyclicGraphException>() ? Error.Many(graph.Components.Cyclic.Map(cyclic)) : error);

        public Fin<Seq<Seq<TVertex>>> Layers(Func<Seq<TVertex>, Error> cyclic)
            => graph.SourceFirst(cyclic).Map(ordered => {
                (HashMap<TVertex, int> ranks, int depth) = ordered.Fold(
                    (Ranks: HashMap<TVertex, int>(), Depth: -1),
                    (held, vertex) => {
                        int rank = held.Ranks.Find(vertex).IfNone(0);
                        int next = rank + 1;
                        HashMap<TVertex, int> updated = graph.OutEdges(vertex).Aggregate(
                            held.Ranks.AddOrUpdate(vertex, rank),
                            (known, edge) => known.AddOrUpdate(edge.Target, existing => int.Max(existing, next), next));
                        return (Ranks: updated, Depth: int.Max(held.Depth, rank));
                    });
                return Partitioned(ordered, depth + 1, vertex => ranks[vertex]);
            });

        public Option<Seq<TEdge>> ShortestPath(TVertex source, TVertex target, CancellationToken cancellationToken = default)
            => graph.DirectedBfs(source, target, outEdgesFilter: null, cancellationToken);

        public Option<Seq<TEdge>> ShortestPath(TVertex source, TVertex target, Func<TEdge, bool> edgeFilter, CancellationToken cancellationToken = default)
            => graph.DirectedBfs(source, target, edges => edges.Where(edgeFilter), cancellationToken);

        public Option<(Seq<TEdge> Path, double Distance)> ShortestPath(TVertex source, TVertex target, Func<TEdge, double> weight, CancellationToken cancellationToken = default)
            => graph.DirectedWeighted(source, target, () => {
                DijkstraShortestPathAlgorithm<TVertex, TEdge> search = new(graph, weight);
                search.ExamineVertex += AbortAt(search, target, cancellationToken);
                return search;
            }, cancellationToken);

        public Option<(Seq<TEdge> Path, double Distance)> ShortestPath(
            TVertex source, TVertex target, Func<TEdge, double> weight, Func<TVertex, double> heuristic, CancellationToken cancellationToken = default)
            => graph.DirectedWeighted(source, target, () => {
                AStarShortestPathAlgorithm<TVertex, TEdge> search = new(graph, weight, heuristic);
                search.ExamineVertex += AbortAt(search, target, cancellationToken);
                return search;
            }, cancellationToken);

        private Option<Seq<TEdge>> DirectedBfs(
            TVertex source, TVertex target, Func<IEnumerable<TEdge>, IEnumerable<TEdge>>? outEdgesFilter, CancellationToken cancellationToken)
            => WithinEndpoints(graph, source, target, Seq<TEdge>(), () => {
                BreadthFirstSearchAlgorithm<TVertex, TEdge> search = outEdgesFilter is { } filter
                    ? new(host: null, graph, new QuikGraph.Collections.Queue<TVertex>(), new Dictionary<TVertex, GraphColor>(graph.VertexCount), filter)
                    : new(graph, new QuikGraph.Collections.Queue<TVertex>(), new Dictionary<TVertex, GraphColor>(graph.VertexCount));
                VertexPredecessorRecorderObserver<TVertex, TEdge> predecessors = new();
                using IDisposable observation = predecessors.Attach(search);
                using CancellationTokenRegistration registration = cancellationToken.Register(search.Abort);
                search.DiscoverVertex += AbortAt(search, target, cancellationToken);
                search.Compute(source);
                cancellationToken.ThrowIfCancellationRequested();
                return predecessors.TryGetPath(target, out IEnumerable<TEdge> path) ? Some(toSeq(path).Strict()) : None;
            }, cancellationToken);

        private Option<(Seq<TEdge> Path, double Distance)> DirectedWeighted(
            TVertex source, TVertex target, Func<ShortestPathAlgorithmBase<TVertex, TEdge, IVertexListGraph<TVertex, TEdge>>> create, CancellationToken cancellationToken)
            => WithinEndpoints(graph, source, target, (Path: Seq<TEdge>(), Distance: 0d), () => {
                ShortestPathAlgorithmBase<TVertex, TEdge, IVertexListGraph<TVertex, TEdge>> search = create();
                VertexPredecessorRecorderObserver<TVertex, TEdge> predecessors = new();
                using IDisposable observation = predecessors.Attach(search);
                using CancellationTokenRegistration registration = cancellationToken.Register(search.Abort);
                search.Compute(source);
                cancellationToken.ThrowIfCancellationRequested();
                return search.TryGetDistance(target, out double distance) && double.IsFinite(distance) && predecessors.TryGetPath(target, out IEnumerable<TEdge> path)
                    ? Some((Path: toSeq(path).Strict(), Distance: distance))
                    : None;
            }, cancellationToken);
    }

    // --- [UNDIRECTED]

    extension<TVertex, TEdge>(IUndirectedGraph<TVertex, TEdge> graph) where TVertex : notnull where TEdge : IEdge<TVertex> {
        public Seq<Seq<TVertex>> Components {
            get {
                Dictionary<TVertex, int> labels = new(graph.VertexCount);
                return Partitioned(graph.Vertices, graph.ConnectedComponents(labels), vertex => labels[vertex]);
            }
        }

        public Option<Seq<TEdge>> ShortestPath(TVertex source, TVertex target, CancellationToken cancellationToken = default)
            => WithinEndpoints(graph, source, target, Seq<TEdge>(), () => {
                UndirectedBreadthFirstSearchAlgorithm<TVertex, TEdge> search = new(
                    graph, new QuikGraph.Collections.Queue<TVertex>(), new Dictionary<TVertex, GraphColor>(graph.VertexCount));
                UndirectedVertexPredecessorRecorderObserver<TVertex, TEdge> predecessors = new();
                using IDisposable observation = predecessors.Attach(search);
                using CancellationTokenRegistration registration = cancellationToken.Register(search.Abort);
                search.DiscoverVertex += AbortAt(search, target, cancellationToken);
                search.Compute(source);
                cancellationToken.ThrowIfCancellationRequested();
                return predecessors.TryGetPath(target, out IEnumerable<TEdge> path) ? Some(toSeq(path).Strict()) : None;
            }, cancellationToken);

        public Option<(Seq<TEdge> Path, double Distance)> ShortestPath(TVertex source, TVertex target, Func<TEdge, double> weight, CancellationToken cancellationToken = default)
            => WithinEndpoints(graph, source, target, (Path: Seq<TEdge>(), Distance: 0d), () => {
                UndirectedDijkstraShortestPathAlgorithm<TVertex, TEdge> search = new(graph, weight);
                UndirectedVertexPredecessorRecorderObserver<TVertex, TEdge> predecessors = new();
                using IDisposable observation = predecessors.Attach(search);
                using CancellationTokenRegistration registration = cancellationToken.Register(search.Abort);
                search.ExamineVertex += AbortAt(search, target, cancellationToken);
                search.Compute(source);
                cancellationToken.ThrowIfCancellationRequested();
                return search.TryGetDistance(target, out double distance) && double.IsFinite(distance) && predecessors.TryGetPath(target, out IEnumerable<TEdge> path)
                    ? Some((Path: toSeq(path).Strict(), Distance: distance))
                    : None;
            }, cancellationToken);
    }

    // --- [REACHABILITY]

    public static IO<(Seq<TVertex> Vertices, HashMap<TVertex, Fin<TRead>> Readings)> Reach<TVertex, TRead>(
        Seq<TVertex> roots, Func<TVertex, IO<TRead>> read, Func<TVertex, TRead, Seq<TVertex>> neighbors) where TVertex : notnull
        => ReachWithin(roots, read, neighbors, maxDepth: None);

    public static IO<(Seq<TVertex> Vertices, HashMap<TVertex, Fin<TRead>> Readings)> Reach<TVertex, TRead>(
        Seq<TVertex> roots, Func<TVertex, IO<TRead>> read, Func<TVertex, TRead, Seq<TVertex>> neighbors, int maxDepth) where TVertex : notnull
        => ReachWithin(roots, read, neighbors, Some(maxDepth));

    private static IO<(Seq<TVertex> Vertices, HashMap<TVertex, Fin<TRead>> Readings)> ReachWithin<TVertex, TRead>(
        Seq<TVertex> roots, Func<TVertex, IO<TRead>> read, Func<TVertex, TRead, Seq<TVertex>> neighbors, Option<int> maxDepth) where TVertex : notnull
        => IO.lift(() => roots.Distinct().Strict()).Bind(first => Monad.recur<IO, Search<TVertex, TRead>, Search<TVertex, TRead>>(
            new(first, [], HashMap<TVertex, Fin<TRead>>(), Depth: 0),
            state => state.Frontier.IsEmpty || maxDepth.Exists(limit => state.Depth > limit)
                ? IO.pure(Next.Done<Search<TVertex, TRead>, Search<TVertex, TRead>>(state))
                : state.Frontier.MapM(vertex =>
                    (IO.lift(() => read(vertex)).Flatten().Map(Fin.Succ)
                     | @catch(error => state.Depth > 0 && error.IsExpected && !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<TRead>(error))))
                    .Map(reading => (Vertex: vertex, Reading: reading)))
                    .Map(layer => {
                        HashMap<TVertex, Fin<TRead>> readings = state.Readings.AddRange(layer);
                        Seq<Seq<TVertex>> layers = state.Layers.Add(state.Frontier);
                        return maxDepth.Exists(limit => state.Depth >= limit)
                            ? Next.Done<Search<TVertex, TRead>, Search<TVertex, TRead>>(new([], layers, readings, state.Depth + 1))
                            : layer.Bind(row => row.Reading.ToSeq().Bind(value => neighbors(row.Vertex, value)))
                                .Filter(vertex => !readings.ContainsKey(vertex)).Distinct().Strict() switch {
                                    { IsEmpty: true } => Next.Done<Search<TVertex, TRead>, Search<TVertex, TRead>>(new([], layers, readings, state.Depth + 1)),
                                    var frontier => Next.Loop<Search<TVertex, TRead>, Search<TVertex, TRead>>(new(frontier, layers, readings, state.Depth + 1)),
                                };
                    }))).As().Map(static state => (Vertices: state.Layers.Flatten().Strict(), state.Readings));

    // --- [SUPPORT]

    private static Seq<Seq<TVertex>> Partitioned<TVertex>(IEnumerable<TVertex> vertices, int count, Func<TVertex, int> label) where TVertex : notnull {
        ILookup<int, TVertex> groups = vertices.ToLookup(label);
        return toSeq(Enumerable.Range(0, count).Select(index => toSeq(groups[index]).Strict())).Strict();
    }

    private static Option<TResult> WithinEndpoints<TVertex, TResult>(
        IImplicitVertexSet<TVertex> vertices, TVertex source, TVertex target, TResult trivial, Func<Option<TResult>> search, CancellationToken cancellationToken) where TVertex : notnull {
        cancellationToken.ThrowIfCancellationRequested();
        return (vertices.ContainsVertex(source) && vertices.ContainsVertex(target), EqualityComparer<TVertex>.Default.Equals(source, target)) switch {
            (false, _) => None,
            (true, true) => Some(trivial),
            (true, false) => search(),
        };
    }

    private static VertexAction<TVertex> AbortAt<TVertex>(IComputation search, TVertex target, CancellationToken cancellationToken) where TVertex : notnull {
        EqualityComparer<TVertex> comparer = EqualityComparer<TVertex>.Default;
        return vertex => {
            if (comparer.Equals(vertex, target) || cancellationToken.IsCancellationRequested)
                search.Abort();
        };
    }

    private sealed record Search<TVertex, TRead>(Seq<TVertex> Frontier, Seq<Seq<TVertex>> Layers, HashMap<TVertex, Fin<TRead>> Readings, int Depth) where TVertex : notnull;
}
