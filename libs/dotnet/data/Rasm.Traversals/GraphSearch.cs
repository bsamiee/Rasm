using System.Collections.Generic;
using LanguageExt.ClassInstances;
using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Algorithms.ConnectedComponents;
using QuikGraph.Algorithms.Observers;
using QuikGraph.Algorithms.Search;
using QuikGraph.Algorithms.ShortestPath;

namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GraphSearch {
    private readonly record struct Frontier<TVertex, TRead>(Seq<TVertex> Pending, Seq<Seq<TVertex>> Layers, HashMap<TVertex, Fin<TRead>> Readings) where TVertex : notnull;

    extension<TVertex, TEdge>(IVertexListGraph<TVertex, TEdge> graph) where TVertex : notnull where TEdge : IEdge<TVertex> {
        public (Seq<Seq<TVertex>> All, Seq<Seq<TVertex>> Cyclic) Components {
            get {
                Seq<Seq<TVertex>> groups = graph.Decompose(static search => search.Compute()).Groups;
                return (groups, groups.Filter(component => component.Count > 1 || component.Head.Exists(vertex => graph.ContainsEdge(vertex, vertex))).Strict());
            }
        }

        public Fin<Seq<TVertex>> SourceFirst(Func<Seq<TVertex>, Error> cyclic)
            => Try.lift(() => toSeq(graph.TopologicalSort()).Strict()).Run()
                .MapFail(error => error.HasException<NonAcyclicGraphException>() ? Error.Many(graph.Components.Cyclic.Map(cyclic)) : error);

        public Fin<Seq<Seq<TVertex>>> Layers(Func<Seq<TVertex>, Error> cyclic)
            => graph.SourceFirst(cyclic).Map(ordered => {
                HashMap<TVertex, int> ranks = ordered.Fold(HashMap<TVertex, int>(), (known, vertex) => {
                    int next = known.Find(vertex).IfNone(0) + 1;
                    return graph.OutEdges(vertex).Aggregate(known, (held, edge) => held.AddOrUpdate(edge.Target, rank => int.Max(rank, next), next));
                });
                return Partitioned(ordered, vertex => ranks.Find(vertex).IfNone(0));
            });

        public Seq<Seq<TEdge>> CycleWitnesses(CancellationToken cancellationToken = default) {
            cancellationToken.ThrowIfCancellationRequested();
            (Seq<Seq<TVertex>> groups, Dictionary<TVertex, int> labels) = graph.Decompose(search => Compute(search, search.Compute, cancellationToken));
            Seq<Seq<TEdge>> witnesses = groups.Choose(component => {
                cancellationToken.ThrowIfCancellationRequested();
                TVertex origin = component[0];
                int label = labels[origin];
                return graph.TryGetEdge(origin, origin, out TEdge loop) switch {
                    true => Some(Seq(loop)),
                    false when component.Count > 1 => component.ToAdjacencyGraph(
                        vertex => graph.OutEdges(vertex).Where(edge => InComponent(edge, label)), graph.AllowParallelEdges).CycleFrom(origin, cancellationToken),
                    false => None,
                };
            }).Strict();
            cancellationToken.ThrowIfCancellationRequested();
            return witnesses;

            bool InComponent(TEdge edge, int label) {
                cancellationToken.ThrowIfCancellationRequested();
                return labels[edge.Target] == label;
            }
        }

        public Option<Seq<TEdge>> ShortestCycle(TVertex origin, CancellationToken cancellationToken = default) {
            cancellationToken.ThrowIfCancellationRequested();
            return graph.ContainsVertex(origin) switch {
                false => None,
                true when graph.TryGetEdge(origin, origin, out TEdge loop) => Some(Seq(loop)),
                true => graph.CycleFrom(origin, cancellationToken),
            };
        }

        public Option<Seq<TEdge>> ShortestPath(TVertex source, TVertex target, Func<TEdge, bool>? edgeFilter = null, CancellationToken cancellationToken = default)
            => WithinEndpoints(graph, source, target, Seq<TEdge>(), () => {
                BreadthFirstSearchAlgorithm<TVertex, TEdge> search = StopAt(graph.BreadthFirst(edgeFilter), target, static (run, stop) => run.DiscoverVertex += stop);
                VertexPredecessorRecorderObserver<TVertex, TEdge> predecessors = new();
                return RunPath<TVertex, TEdge>(search, () => search.Compute(source), predecessors.Attach(search), target, predecessors.TryGetPath, cancellationToken);
            }, cancellationToken);

        public Option<(Seq<TEdge> Path, double Distance)> ShortestPath(
            TVertex source, TVertex target, Func<TEdge, double> weight, Func<TVertex, double>? heuristic = null, CancellationToken cancellationToken = default)
            => WithinEndpoints(graph, source, target, (Path: Seq<TEdge>(), Distance: 0d), () => {
                ShortestPathAlgorithmBase<TVertex, TEdge, IVertexListGraph<TVertex, TEdge>> search = heuristic is null
                    ? StopAt(new DijkstraShortestPathAlgorithm<TVertex, TEdge>(graph, weight), target, static (run, stop) => run.ExamineVertex += stop)
                    : StopAt(new AStarShortestPathAlgorithm<TVertex, TEdge>(graph, weight, heuristic), target, static (run, stop) => run.ExamineVertex += stop);
                VertexPredecessorRecorderObserver<TVertex, TEdge> predecessors = new();
                return RunPath<TVertex, TEdge>(search, () => search.Compute(source), predecessors.Attach(search), target, predecessors.TryGetPath, cancellationToken)
                    .Bind(path => WeightedPath(target, search, path));
            }, cancellationToken);

        public Seq<TVertex> Reachable(Seq<TVertex> roots, Func<TEdge, bool>? edgeFilter = null) {
            ImmutableHashSet<TVertex> first = roots.Filter(graph.ContainsVertex).ToImmutableHashSet();
            ImmutableHashSet<TVertex> reached = LanguageExt.List.unfold((Pending: first, Seen: first), state => {
                ImmutableHashSet<TVertex> next = state.Pending.SelectMany(graph.OutEdges)
                    .Where(edge => (edgeFilter is null || edgeFilter(edge)) && !state.Seen.Contains(edge.Target))
                    .Select(static edge => edge.Target).ToImmutableHashSet();
                return next.IsEmpty ? None : Some((Pending: next, Seen: state.Seen.Union(next)));
            }).Last().Seen;
            return toSeq(graph.Vertices).Filter(reached.Contains).Strict();
        }

        private BreadthFirstSearchAlgorithm<TVertex, TEdge> BreadthFirst(Func<TEdge, bool>? edgeFilter = null)
            => new(host: null, graph, new QuikGraph.Collections.Queue<TVertex>(), new Dictionary<TVertex, GraphColor>(graph.VertexCount),
                edgeFilter is null ? static edges => edges : edges => edges.Where(edgeFilter));

        private (Seq<Seq<TVertex>> Groups, Dictionary<TVertex, int> Labels) Decompose(Action<StronglyConnectedComponentsAlgorithm<TVertex, TEdge>> compute) {
            Dictionary<TVertex, int> labels = [with(graph.VertexCount)];
            StronglyConnectedComponentsAlgorithm<TVertex, TEdge> search = new(graph, labels);
            compute(search);
            return (Partitioned(graph.Vertices, vertex => search.ComponentCount - 1 - labels[vertex]), labels);
        }

        private Option<Seq<TEdge>> CycleFrom(TVertex origin, CancellationToken cancellationToken) {
            BreadthFirstSearchAlgorithm<TVertex, TEdge> search = graph.BreadthFirst();
            VertexPredecessorRecorderObserver<TVertex, TEdge> predecessors = new();
            using IDisposable observation = predecessors.Attach(search);
            Option<TEdge> closing = None;
            search.ExamineEdge += edge => {
                if (closing.IsNone && EqualityComparer<TVertex>.Default.Equals(edge.Target, origin)) {
                    closing = Some(edge);
                    search.Abort();
                }
            };
            Compute(search, () => search.Compute(origin), cancellationToken);
            return closing.Bind(edge => predecessors.TryGetPath(edge.Source, out IEnumerable<TEdge> prefix)
                ? Some(toSeq(prefix.Append(edge)).Strict())
                : None);
        }
    }

    extension<TVertex, TEdge>(IUndirectedGraph<TVertex, TEdge> graph) where TVertex : notnull where TEdge : IEdge<TVertex> {
        public Seq<Seq<TVertex>> Components {
            get {
                Dictionary<TVertex, int> labels = [with(graph.VertexCount)];
                graph.ConnectedComponents(labels);
                return Partitioned(graph.Vertices, vertex => labels[vertex]);
            }
        }

        public Option<Seq<TEdge>> ShortestPath(TVertex source, TVertex target, CancellationToken cancellationToken = default)
            => WithinEndpoints(graph, source, target, Seq<TEdge>(), () => {
                UndirectedBreadthFirstSearchAlgorithm<TVertex, TEdge> search = StopAt(new UndirectedBreadthFirstSearchAlgorithm<TVertex, TEdge>(
                    graph, new QuikGraph.Collections.Queue<TVertex>(), new Dictionary<TVertex, GraphColor>(graph.VertexCount)),
                    target, static (run, stop) => run.DiscoverVertex += stop);
                UndirectedVertexPredecessorRecorderObserver<TVertex, TEdge> predecessors = new();
                return RunPath<TVertex, TEdge>(search, () => search.Compute(source), predecessors.Attach(search), target, predecessors.TryGetPath, cancellationToken);
            }, cancellationToken);

        public Option<(Seq<TEdge> Path, double Distance)> ShortestPath(TVertex source, TVertex target, Func<TEdge, double> weight, CancellationToken cancellationToken = default)
            => WithinEndpoints(graph, source, target, (Path: Seq<TEdge>(), Distance: 0d), () => {
                UndirectedDijkstraShortestPathAlgorithm<TVertex, TEdge> search =
                    StopAt(new UndirectedDijkstraShortestPathAlgorithm<TVertex, TEdge>(graph, weight), target, static (run, stop) => run.ExamineVertex += stop);
                UndirectedVertexPredecessorRecorderObserver<TVertex, TEdge> predecessors = new();
                return RunPath<TVertex, TEdge>(search, () => search.Compute(source), predecessors.Attach(search), target, predecessors.TryGetPath, cancellationToken)
                    .Bind(path => WeightedPath(target, search, path));
            }, cancellationToken);
    }

    public static IO<(Seq<TVertex> Vertices, HashMap<TVertex, Fin<TRead>> Readings)> Reach<TVertex, TRead>(
        Seq<TVertex> roots, Func<TVertex, IO<TRead>> read, Func<TVertex, TRead, Seq<TVertex>> neighbors,
        Option<int> maxDepth = default, Func<TVertex, int, Error, bool>? retainFailure = null) where TVertex : notnull {
        Func<TVertex, int, Error, bool> retain = retainFailure ?? (static (_, depth, error) => depth > 0 && error.IsExpected);
        return IO.lift(() => maxDepth.Exists(static limit => limit < 0) ? Seq<TVertex>() : roots.Distinct<EqDefault<TVertex>, TVertex>().Strict())
            .Bind(first => Monad.recur<IO, Frontier<TVertex, TRead>, Frontier<TVertex, TRead>>(new(first, [], HashMap<TVertex, Fin<TRead>>()), Advance))
            .Map(static state => (Vertices: state.Layers.Flatten().Strict(), state.Readings));

        K<IO, Next<Frontier<TVertex, TRead>, Frontier<TVertex, TRead>>> Advance(Frontier<TVertex, TRead> state)
            => state.Pending.IsEmpty
                ? IO.pure(Next.Done<Frontier<TVertex, TRead>, Frontier<TVertex, TRead>>(state))
                : state.Pending.FoldM(state.Readings, (readings, vertex) => ReadAt(vertex, state.Layers.Count).Map(value => readings.Add(vertex, value)))
                    .Map(readings => {
                        Seq<TVertex> pending = maxDepth.Exists(limit => state.Layers.Count == limit)
                            ? []
                            : state.Pending.Bind(vertex => readings[vertex].ToSeq().Bind(value => neighbors(vertex, value)))
                                .Filter(vertex => !readings.ContainsKey(vertex)).Distinct<EqDefault<TVertex>, TVertex>().Strict();
                        return Next.Loop<Frontier<TVertex, TRead>, Frontier<TVertex, TRead>>(new(pending, state.Layers.Add(state.Pending), readings));
                    });

        IO<Fin<TRead>> ReadAt(TVertex vertex, int depth)
            => IO.liftVAsync(scope => read(vertex).RunAsync(scope)).Map(Fin.Succ)
                | @catch(error => !error.Is(Errors.Cancelled) && retain(vertex, depth, error), static error => IO.pure(Fin.Fail<TRead>(error)));
    }

    private static Seq<Seq<TVertex>> Partitioned<TVertex>(IEnumerable<TVertex> vertices, Func<TVertex, int> label) {
        ILookup<int, TVertex> groups = vertices.ToLookup(label);
        return toSeq(Enumerable.Range(0, groups.Count).Select(index => toSeq(groups[index]).Strict())).Strict();
    }

    private static Option<TResult> WithinEndpoints<TVertex, TResult>(
        IImplicitVertexSet<TVertex> vertices, TVertex source, TVertex target, TResult trivial, Func<Option<TResult>> search, CancellationToken cancellationToken) where TVertex : notnull {
        cancellationToken.ThrowIfCancellationRequested();
        return !vertices.ContainsVertex(source) || !vertices.ContainsVertex(target) ? None
            : EqualityComparer<TVertex>.Default.Equals(source, target) ? Some(trivial) : search();
    }

    private static TSearch StopAt<TSearch, TVertex>(TSearch search, TVertex target, Action<TSearch, VertexAction<TVertex>> onVisit) where TSearch : class, IComputation {
        onVisit(search, vertex => {
            if (EqualityComparer<TVertex>.Default.Equals(vertex, target))
                search.Abort();
        });
        return search;
    }

    private static void Compute(IComputation search, Action run, CancellationToken cancellationToken) {
        cancellationToken.ThrowIfCancellationRequested();
        using CancellationTokenRegistration registration = cancellationToken.Register(search.Abort);
        search.Started += (_, _) => {
            if (cancellationToken.IsCancellationRequested)
                search.Abort();
        };
        run();
        cancellationToken.ThrowIfCancellationRequested();
    }

    private static Option<Seq<TEdge>> RunPath<TVertex, TEdge>(
        IComputation search, Action run, IDisposable observation, TVertex target, TryFunc<TVertex, IEnumerable<TEdge>> path, CancellationToken cancellationToken) {
        using (observation) {
            Compute(search, run, cancellationToken);
            return path(target, out IEnumerable<TEdge> edges) ? Some(toSeq(edges).Strict()) : None;
        }
    }

    private static Option<(Seq<TEdge> Path, double Distance)> WeightedPath<TVertex, TEdge>(TVertex target, IDistancesCollection<TVertex> distances, Seq<TEdge> path)
        => distances.TryGetDistance(target, out double total) && double.IsFinite(total) ? Some((Path: path, Distance: total)) : None;
}
