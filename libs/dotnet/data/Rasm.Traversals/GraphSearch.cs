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
    private readonly record struct Frontier<TVertex, TRead>(Seq<TVertex> Pending, Seq<TVertex> Vertices, int Depth, HashMap<TVertex, Fin<TRead>> Readings) where TVertex : notnull;

    private static IEnumerable<T> Cancellable<T>(IEnumerable<T> items, CancellationToken cancellationToken)
        => !cancellationToken.CanBeCanceled ? items : items.Select(item => {
            cancellationToken.ThrowIfCancellationRequested();
            return item;
        });

    private static Seq<Seq<TVertex>> Partitioned<TVertex>(IEnumerable<TVertex> vertices, Func<TVertex, int> label, CancellationToken cancellationToken) {
        ILookup<int, TVertex> groups = Cancellable(vertices, cancellationToken).ToLookup(label);
        return [.. Enumerable.Range(0, groups.Count).Select(index => toSeq(groups[index]).Strict())];
    }

    private static TSearch StopAt<TSearch, TVertex>(TSearch search, TVertex target, Action<TSearch, VertexAction<TVertex>> onVisit) where TSearch : class, IComputation {
        onVisit(search, vertex => {
            if (EqualityComparer<TVertex>.Default.Equals(vertex, target))
                search.Abort();
        });
        return search;
    }

    private static void Compute(IComputation search, CancellationToken cancellationToken) {
        cancellationToken.ThrowIfCancellationRequested();
        using CancellationTokenRegistration registration = cancellationToken.Register(search.Abort);
        search.Started += (_, _) => cancellationToken.ThrowIfCancellationRequested();
        search.Compute();
        cancellationToken.ThrowIfCancellationRequested();
    }

    private static Option<(Seq<TEdge> Path, double Distance)> Route<TVertex, TEdge, TGraph, TSearch>(
        TGraph graph, TVertex source, TVertex target, Func<TSearch> create,
        Func<IDictionary<TVertex, TEdge>, QuikGraph.Algorithms.Observers.IObserver<TSearch>> recorder, CancellationToken cancellationToken)
        where TVertex : notnull where TEdge : IEdge<TVertex> where TGraph : IVertexSet<TVertex> where TSearch : RootedAlgorithmBase<TVertex, TGraph> {
        cancellationToken.ThrowIfCancellationRequested();
        Option<(Seq<TEdge> Path, double Distance)> result = !graph.ContainsVertex(source) || !graph.ContainsVertex(target) ? None
            : EqualityComparer<TVertex>.Default.Equals(source, target) ? Some((Seq<TEdge>(), 0d)) : Find(create());
        cancellationToken.ThrowIfCancellationRequested();
        return result;

        Option<(Seq<TEdge> Path, double Distance)> Find(TSearch search) {
            Dictionary<TVertex, TEdge> predecessors = [];
            using IDisposable observation = recorder(predecessors).Attach(search);
            search.SetRootVertex(source);
            Compute(search, cancellationToken);
            return !predecessors.TryGetPath(target, out IEnumerable<TEdge> edges) ? None : search switch {
                IDistancesCollection<TVertex> distances when distances.TryGetDistance(target, out double total) && double.IsFinite(total) => Some((toSeq(edges), total)),
                IDistancesCollection<TVertex> => None,
                _ => Some((toSeq(edges), (double)edges.Count())),
            };
        }
    }

    // --- [DIRECTED]

    extension<TVertex, TEdge>(IVertexListGraph<TVertex, TEdge> graph) where TVertex : notnull where TEdge : IEdge<TVertex> {
        public (Seq<Seq<TVertex>> All, Seq<Seq<TVertex>> Cyclic) Components(CancellationToken cancellationToken = default) => graph.Decompose(cancellationToken).Groups;

        public Fin<Seq<TVertex>> SourceFirst(Func<Seq<TVertex>, Error> cyclic, CancellationToken cancellationToken = default) {
            Fin<Seq<TVertex>> order = Try.lift(() => graph.Components(cancellationToken)).Run().Bind<Seq<TVertex>>(groups => groups.Cyclic.IsEmpty
                ? groups.All.Map(static group => group[0]).Strict()
                : Error.Many(toSeq(Cancellable(groups.Cyclic, cancellationToken).Select(cyclic)).Strict()));
            cancellationToken.ThrowIfCancellationRequested();
            return order;
        }

        public Fin<Seq<Seq<TVertex>>> Layers(Func<Seq<TVertex>, Error> cyclic, CancellationToken cancellationToken = default)
            => graph.SourceFirst(cyclic, cancellationToken).Map(ordered => {
                HashMap<TVertex, int> ranks = ordered.Fold(HashMap<TVertex, int>(), (known, vertex) => {
                    cancellationToken.ThrowIfCancellationRequested();
                    int next = known.Find(vertex).IfNone(0) + 1;
                    return Cancellable(graph.OutEdges(vertex), cancellationToken).Aggregate(known, (held, edge) => held.AddOrUpdate(edge.Target, rank => int.Max(rank, next), next));
                });
                return Partitioned(ordered, vertex => ranks.Find(vertex).IfNone(0), cancellationToken);
            });

        public Seq<Seq<TEdge>> CycleWitnesses(CancellationToken cancellationToken = default)
            => graph.Decompose(cancellationToken) switch {
                var ((_, cyclic), labels) when !cyclic.IsEmpty => graph.Cycles(cyclic.Map(static group => group[0]).Strict(),
                    edge => labels[edge.Source] == labels[edge.Target], cancellationToken),
                _ => [],
            };

        public Option<Seq<TEdge>> ShortestCycle(TVertex origin, CancellationToken cancellationToken = default) {
            cancellationToken.ThrowIfCancellationRequested();
            Option<Seq<TEdge>> result = graph.ContainsVertex(origin) switch {
                false => None,
                true when graph.TryGetEdge(origin, origin, out TEdge loop) => Some(Seq(loop)),
                true => graph.Cycles([origin], edgeFilter: null, cancellationToken).Head,
            };
            cancellationToken.ThrowIfCancellationRequested();
            return result;
        }

        public Option<Seq<TEdge>> ShortestPath(TVertex source, TVertex target, Func<TEdge, bool>? edgeFilter = null, CancellationToken cancellationToken = default)
            => Route(graph, source, target, BreadthFirstSearchAlgorithm<TVertex, TEdge> () =>
                StopAt(graph.BreadthFirst([], edgeFilter, cancellationToken), target, static (run, stop) => run.DiscoverVertex += stop),
                static (IDictionary<TVertex, TEdge> path) => new VertexPredecessorRecorderObserver<TVertex, TEdge>(path), cancellationToken).Map(static route => route.Path);

        public Option<(Seq<TEdge> Path, double Distance)> ShortestPath(
            TVertex source, TVertex target, Func<TEdge, double> weight, Func<TVertex, double>? heuristic = null, CancellationToken cancellationToken = default)
            => Route(graph, source, target, ShortestPathAlgorithmBase<TVertex, TEdge, IVertexListGraph<TVertex, TEdge>> () => heuristic is null
                ? StopAt(new DijkstraShortestPathAlgorithm<TVertex, TEdge>(graph, weight), target, static (run, stop) => run.ExamineVertex += stop)
                : StopAt(new AStarShortestPathAlgorithm<TVertex, TEdge>(graph, weight, heuristic), target, static (run, stop) => run.ExamineVertex += stop),
                static (IDictionary<TVertex, TEdge> path) => new VertexPredecessorRecorderObserver<TVertex, TEdge>(path), cancellationToken);

        public Seq<TVertex> Reachable(Seq<TVertex> roots, Func<TEdge, bool>? edgeFilter = null, CancellationToken cancellationToken = default) {
            cancellationToken.ThrowIfCancellationRequested();
            Seq<TVertex> starts = [.. Cancellable(roots, cancellationToken).Where(graph.ContainsVertex).Distinct()];
            return starts.IsEmpty ? [] : Visited(graph.BreadthFirst(starts.Init, edgeFilter, cancellationToken));

            Seq<TVertex> Visited(BreadthFirstSearchAlgorithm<TVertex, TEdge> search) {
                search.SetRootVertex(starts[^1]);
                Compute(search, cancellationToken);
                return [.. Cancellable(graph.Vertices, cancellationToken).Where(vertex => search.GetVertexColor(vertex) is GraphColor.Black)];
            }
        }

        private ((Seq<Seq<TVertex>> All, Seq<Seq<TVertex>> Cyclic) Groups, Dictionary<TVertex, int> Labels) Decompose(CancellationToken cancellationToken) {
            cancellationToken.ThrowIfCancellationRequested();
            Dictionary<TVertex, int> labels = [with(graph.VertexCount)];
            StronglyConnectedComponentsAlgorithm<TVertex, TEdge> search = new(graph, labels);
            Compute(search, cancellationToken);
            Seq<Seq<TVertex>> groups = Partitioned(graph.Vertices, vertex => search.ComponentCount - 1 - labels[vertex], cancellationToken);
            Seq<Seq<TVertex>> cyclic = [.. Cancellable(groups, cancellationToken).Where(group => group.Count > 1 || graph.ContainsEdge(group[0], group[0]))];
            return ((groups, cyclic), labels);
        }

        private BreadthFirstSearchAlgorithm<TVertex, TEdge> BreadthFirst(Seq<TVertex> additional, Func<TEdge, bool>? edgeFilter, CancellationToken cancellationToken) {
            QuikGraph.Collections.Queue<TVertex> queue = new();
            Dictionary<TVertex, GraphColor> colors = [with(graph.VertexCount)];
            BreadthFirstSearchAlgorithm<TVertex, TEdge> search = new(host: null, graph, queue, colors,
                edges => edgeFilter is null ? Cancellable(edges, cancellationToken) : Cancellable(edges, cancellationToken).Where(edgeFilter));
            search.StartVertex += _ => additional.Iter(vertex => {
                cancellationToken.ThrowIfCancellationRequested();
                colors[vertex] = GraphColor.Gray;
                queue.Enqueue(vertex);
            });
            return search;
        }

        private Seq<Seq<TEdge>> Cycles(Seq<TVertex> origins, Func<TEdge, bool>? edgeFilter, CancellationToken cancellationToken) {
            BreadthFirstSearchAlgorithm<TVertex, TEdge> search = graph.BreadthFirst(origins.Init, edgeFilter, cancellationToken);
            search.SetRootVertex(origins[^1]);
            VertexPredecessorRecorderObserver<TVertex, TEdge> predecessors = new();
            using IDisposable observation = predecessors.Attach(search);
            Dictionary<TVertex, TEdge> closing = [with(origins.Count)];
            search.NonTreeEdge += edge => {
                if (!predecessors.VerticesPredecessors.ContainsKey(edge.Target) && closing.TryAdd(edge.Target, edge) && closing.Count == origins.Count)
                    search.Abort();
            };
            Compute(search, cancellationToken);
            return origins.Choose(origin => {
                cancellationToken.ThrowIfCancellationRequested();
                return closing.TryGetValue(origin, out TEdge? edge)
                    ? Some(predecessors.TryGetPath(edge.Source, out IEnumerable<TEdge> prefix) ? toSeq(prefix).Add(edge) : Seq(edge))
                    : Option<Seq<TEdge>>.None;
            }).Strict();
        }
    }

    // --- [UNDIRECTED]

    extension<TVertex, TEdge>(IUndirectedGraph<TVertex, TEdge> graph) where TVertex : notnull where TEdge : IEdge<TVertex> {
        public Seq<Seq<TVertex>> Components(CancellationToken cancellationToken = default) {
            Dictionary<TVertex, int> labels = [with(graph.VertexCount)];
            Compute(new ConnectedComponentsAlgorithm<TVertex, TEdge>(graph, labels), cancellationToken);
            return Partitioned(graph.Vertices, vertex => labels[vertex], cancellationToken);
        }

        public Option<Seq<TEdge>> ShortestPath(TVertex source, TVertex target, CancellationToken cancellationToken = default)
            => Route(graph, source, target, UndirectedBreadthFirstSearchAlgorithm<TVertex, TEdge> () =>
                StopAt(new UndirectedBreadthFirstSearchAlgorithm<TVertex, TEdge>(graph), target, static (run, stop) => run.DiscoverVertex += stop),
                static (IDictionary<TVertex, TEdge> path) => new UndirectedVertexPredecessorRecorderObserver<TVertex, TEdge>(path), cancellationToken).Map(static route => route.Path);

        public Option<(Seq<TEdge> Path, double Distance)> ShortestPath(TVertex source, TVertex target, Func<TEdge, double> weight, CancellationToken cancellationToken = default)
            => Route(graph, source, target, UndirectedDijkstraShortestPathAlgorithm<TVertex, TEdge> () =>
                StopAt(new UndirectedDijkstraShortestPathAlgorithm<TVertex, TEdge>(graph, weight), target, static (run, stop) => run.ExamineVertex += stop),
                static (IDictionary<TVertex, TEdge> path) => new UndirectedVertexPredecessorRecorderObserver<TVertex, TEdge>(path), cancellationToken);
    }

    // --- [IMPLICIT]

    public static Seq<T> Reach<T>(Seq<T> roots, Func<Seq<T>, Seq<T>> next, Option<int> depth = default) where T : notnull {
        IEnumerable<Seq<T>> layers = LanguageExt.List.unfold((roots, toHashSet(roots)), (layer, seen) => {
            Seq<T> found = next(layer).Filter(vertex => !seen.Contains(vertex)).Distinct<EqDefault<T>, T>().Strict();
            return found.IsEmpty ? None : Some((found, found, seen.TryAddRange(found)));
        });
        return roots.IsEmpty ? [] : toSeq(depth.Fold(layers, static (all, count) => all.Take(count)).SelectMany(static layer => layer));
    }

    public static IO<(Seq<TVertex> Vertices, HashMap<TVertex, Fin<TRead>> Readings)> Reach<TVertex, TRead>(
        Seq<TVertex> roots, Func<TVertex, IO<TRead>> read, Func<TVertex, TRead, Seq<TVertex>> neighbors,
        Option<int> maxDepth = default, Func<TVertex, int, Error, bool>? retainFailure = null) where TVertex : notnull {
        Func<TVertex, int, Error, bool> retain = retainFailure ?? (static (_, depth, error) => depth > 0 && error.IsExpected);
        IEqualityComparer<TVertex> equality = Eq.Comparer<EqDefault<TVertex>, TVertex>();
        return IO.token.Bind(token => Monad.recur(new Frontier<TVertex, TRead>(
                maxDepth.Exists(static limit => limit < 0) ? [] : [.. Cancellable(roots, token).Distinct(equality)], [], Depth: 0, HashMap<TVertex, Fin<TRead>>()), state => Advance(state, token)))
            .Map(static state => (state.Vertices, state.Readings));

        K<IO, Next<Frontier<TVertex, TRead>, Frontier<TVertex, TRead>>> Advance(Frontier<TVertex, TRead> state, CancellationToken token)
            => state.Pending.IsEmpty
                ? IO.pure(Next.Done<Frontier<TVertex, TRead>, Frontier<TVertex, TRead>>(state))
                : state.Pending.FoldM(state.Readings, (readings, vertex) => ReadAt(vertex, state.Depth).Map(value => readings.Add(vertex, value)))
                    .Map(readings => {
                        Seq<TVertex> pending = maxDepth.Exists(limit => state.Depth == limit)
                            ? []
                            : [.. Cancellable(state.Pending, token).SelectMany(vertex => readings[vertex].ToSeq().AsEnumerable()
                                    .SelectMany(value => Cancellable(neighbors(vertex, value), token)))
                                .Where(vertex => !readings.ContainsKey(vertex)).Distinct(equality)];
                        return Next.Loop<Frontier<TVertex, TRead>, Frontier<TVertex, TRead>>(new(pending, state.Vertices + state.Pending, state.Depth + 1, readings));
                    });

        IO<Fin<TRead>> ReadAt(TVertex vertex, int depth)
            => IO.lift(() => read(vertex)).Flatten().Map(Fin.Succ)
                | @catch(error => !error.Is(Errors.Cancelled) && !error.HasException<OperationCanceledException>() && retain(vertex, depth, error), static error => IO.pure(Fin.Fail<TRead>(error)));
    }
}
