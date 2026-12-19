use core::iter;
use std::collections::BTreeSet;
use std::sync::LazyLock;

use criterion::Throughput;
use indexmap::IndexMap;
use itertools::{Either, Itertools as _, iproduct};
use petgraph::algo::dijkstra;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph, StableUnGraph};
use petgraph::visit::{Bfs, EdgeRef as _, IntoEdgeReferences as _, VisitMap as _, Visitable as _};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_graphs::networks::NetworkError;
use rasm_graphs::networks::centrality::{Centrality, geodesic};
use rasm_graphs::networks::flows::{Flow, maximum};
use rasm_graphs::networks::paths::{Catchment, Paths, Route, route};
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use typed_floats::tf64::PositiveFinite;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Degree {
    Sparse,
    PowerLaw,
}

impl Degree {
    fn edges(self, count: usize) -> impl Iterator<Item = (usize, usize)> {
        let ring = (0..count).map(move |node| (node, (node + 1) % count));
        ring.chain(match self {
            Self::Sparse => Either::Left((0..count).flat_map(move |node| [(node, (node + 7) % count), (node, (node + 23) % count)])),
            Self::PowerLaw => {
                let mut generator = ChaCha8Rng::seed_from_u64(0x73EA);
                Either::Right(
                    (3..count)
                        .scan(vec![0, 1, 2, 0, 1, 2], move |stubs, node| {
                            let available = |target: usize| target + 1 != node && (node + 1 != count || target != 0);
                            let mut drawn = iter::repeat_with(|| stubs[generator.random_range(0..stubs.len())]);
                            let first = drawn.by_ref().find(|&target| available(target))?;
                            let second = drawn.find(|&target| target != first && available(target))?;
                            stubs.extend([first, second, node, node, node, node]);
                            Some([(node, first), (node, second)])
                        })
                        .flatten(),
                )
            }
        })
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNIT: PositiveFinite = as_const!(PositiveFinite, 1.0);
const QUERIES: usize = 32;
const TERMINALS: usize = 16;

// --- [MODELS] --------------------------------------------------------------------------

struct Centralities {
    expected: Vec<Centrality>,
    graph: StableUnGraph<(), u16>,
}

impl Centralities {
    fn new(degree: Degree, count: usize) -> Self {
        let graph = network(degree.edges(count), |_, _| 1);
        let nodes = graph.node_count();
        let reach = f64::from((nodes - 1).strict_cast::<u32>());
        let mut expected = vec![Centrality::default(); nodes];
        let mut bfs = Bfs::new(&graph, NodeIndex::new(0));
        let mut distances = vec![u32::MAX; nodes];
        let mut paths = vec![0.0_f64; nodes];
        let mut dependencies = vec![0.0_f64; nodes];
        let mut preceding = Vec::with_capacity(graph.edge_count());
        graph.node_indices().for_each(|origin| {
            graph.reset_map(&mut bfs.discovered);
            bfs.stack.clear();
            bfs.stack.push_back(origin);
            bfs.discovered.visit(origin);
            distances.fill(u32::MAX);
            paths.fill(0.0);
            dependencies.fill(0.0);
            preceding.clear();
            distances[origin.index()] = 0;
            paths[origin.index()] = 1.0;
            let (farness, gravity) = iter::from_fn(|| bfs.next(&graph)).skip(1).fold((0.0, 0.0), |(farness, gravity), node| {
                let adjacent = graph.neighbors(node).map(NodeIndex::index);
                let nearest = adjacent.clone().map(|neighbor| distances[neighbor]).min().unwrap_or(u32::MAX);
                let distance = nearest.saturating_add(1);
                distances[node.index()] = distance;
                paths[node.index()] = adjacent.filter(|&neighbor| distances[neighbor] == nearest).inspect(|&neighbor| preceding.push((node.index(), neighbor))).map(|neighbor| paths[neighbor]).sum();
                (farness + f64::from(distance), gravity + f64::from(distance).recip())
            });
            preceding.iter().rev().for_each(|&(node, before)| {
                dependencies[before] = (paths[before] / paths[node]).mul_add(dependencies[node] + 0.5, dependencies[before]);
            });
            dependencies[origin.index()] = 0.0;
            iter::zip(&mut expected, &dependencies).for_each(|(total, &share)| total.betweenness += share);
            expected[origin.index()] += Centrality { reach, farness, gravity, ..Centrality::default() };
        });
        Self { expected, graph }
    }
}

struct Routes {
    landmark: Vec<u16>,
    length: u32,
    pairs: Vec<(NodeIndex, NodeIndex)>,
    graph: StableUnGraph<(), u16>,
}

impl Routes {
    fn between(&self, source: NodeIndex, sink: NodeIndex) -> Result<Option<Route<(NodeIndex, NodeIndex)>>, NetworkError<NodeIndex, EdgeIndex>> {
        let found = route(&self.graph, source, |node| node == sink, |_| UNIT, |node| PositiveFinite::from(self.landmark[node.index()].abs_diff(self.landmark[sink.index()])))?;
        Ok(found.map(|Route { distance, steps }| Route { distance, steps: steps.into_iter().map(|edge| (edge.source(), edge.target())).collect() }))
    }
}

struct Terminals {
    graph: StableUnGraph<(), u16>,
    supply: BTreeSet<NodeIndex>,
    demand: BTreeSet<NodeIndex>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn network(edges: impl Iterator<Item = (usize, usize)>, weight: impl Fn(usize, usize) -> u16) -> StableUnGraph<(), u16> {
    StableUnGraph::from_edges(edges.map(|(source, target)| (NodeIndex::new(source), NodeIndex::new(target), weight(source, target))))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    const GRIDS: [(usize, usize); 2] = [(25, 40), (250, 400)];
    static GRAPH_GRIDS: LazyLock<[StableDiGraph<(), ()>; GRIDS.len()]> = LazyLock::new(|| {
        GRIDS.map(|(rows, columns)| {
            let node = |row, column| NodeIndex::new(row * columns + column);
            StableDiGraph::from_edges(iproduct!(0..rows, 0..columns).flat_map(|(row, column)| {
                [(row + 1 < rows).then_some((node(row, column), node(row + 1, column))), (column + 1 < columns).then_some((node(row, column), node(row, column + 1)))].into_iter().flatten()
            }))
        })
    });
    let medium = [200_usize, 20_000];
    Case::new(
        iproduct!(Degree::VARIANTS, medium),
        |(&degree, count)| Id::new("centrality", degree.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
        |(&degree, count)| Centralities::new(degree, count),
        |centralities| geodesic(&centralities.graph, centralities.graph.node_indices(), |_| UNIT, |_, cost| cost, |_| UNIT, f64::recip, Catchment { .. }),
        |centralities, scored| {
            let scores = scored.as_ref().or_refuse("geodesic refused the network")?;
            Refused::equal(scores.len(), centralities.expected.len(), "every node holds a score")?;
            iter::zip(scores.values(), &centralities.expected)
                .flat_map(|(found, wanted)| [(found.reach, wanted.reach), (found.farness, wanted.farness), (found.gravity, wanted.gravity), (found.betweenness, wanted.betweenness)])
                .try_for_each(|(actual, expected)| Refused::near(actual, expected, 1.0e-8 * expected.abs().max(1.0), "score equals the independent Brandes recurrence"))?;
            Ok(digest(centralities.expected.iter().flat_map(|score| [score.reach, score.farness, score.gravity, score.betweenness]).map(|value| value.to_bits().to_le_bytes())))
        },
    )
    .map(Case::pooled)
    .chain(Case::stateful(
        GRIDS.into_iter().enumerate(),
        |(_, (rows, columns))| Id::new("catchment", "grid", Size::new((rows * columns).strict_cast::<u64>(), "nodes")),
        |(index, (rows, columns))| {
            let paths = iproduct!(0..rows, 0..columns)
                .scan(vec![1.0; columns], |north, (row, column)| {
                    north[column] += match (row, column) {
                        (0, _) | (_, 0) => 0.0,
                        _ => north[column - 1],
                    };
                    Some(north[column])
                })
                .collect::<Vec<_>>();
            (Paths::new(&GRAPH_GRIDS[index]), columns, paths)
        },
        |(search, ..)| Ok::<_, NetworkError<NodeIndex, EdgeIndex>>(search.catchment(NodeIndex::new(0), |_| UNIT, |_, cost| cost, Catchment { .. })?.into_iter().collect::<IndexMap<_, _>>()),
        |(_, columns, paths), reached| {
            let reached = reached.as_ref().or_refuse("catchment refused the origin")?;
            Refused::equal(reached.len(), paths.len(), "every grid node is reached")?;
            reached.iter().try_for_each(|(node, reach)| {
                let (row, column) = (node.index() / columns, node.index() % columns);
                let paths = paths[node.index()];
                Refused::near(reach.distance, f64::from((row + column).strict_cast::<u32>()), 0.0, "distance equals the grid walk length")?;
                Refused::near(reach.paths, paths, 1.0e-9 * paths, "path count equals the binomial coefficient")
            })?;
            Ok(digest(reached.iter().map(|(node, reach)| [node.index().strict_cast::<u64>(), reach.distance.to_bits()]).sorted_unstable().flatten().map(u64::to_le_bytes)))
        },
    ))
    .chain(Case::new(
        [1_000_usize, 100_000],
        |count| (Id::new("route", "landmarks", Size::new(count.strict_cast::<u64>(), "nodes")), Throughput::Elements(QUERIES.strict_cast::<u64>())),
        |count| {
            let graph = network(Degree::Sparse.edges(count), |_, _| 1);
            let landmark = dijkstra(&graph, NodeIndex::new(0), None, |_| 1_u32);
            let displacement = count / 3;
            let pairs = (0..QUERIES).map(|query| query * count / QUERIES).map(|source| (NodeIndex::new(source), NodeIndex::new((source + displacement) % count))).collect();
            Routes { landmark: graph.node_indices().map(|node| must(u16::try_from(landmark[&node]))).collect(), length: landmark[&NodeIndex::new(displacement)], pairs, graph }
        },
        |routes| routes.pairs.iter().map(|&(source, sink)| routes.between(source, sink)).collect::<Vec<_>>(),
        |routes, found| {
            Refused::equal(found.len(), routes.pairs.len(), "one answer per query")?;
            iter::zip(found, &routes.pairs).try_for_each(|(answer, &(source, sink))| {
                let Route { distance, steps } = answer.as_ref().or_refuse("route refused its source")?.as_ref().or_refuse("connected route absent")?;
                let terminal = steps
                    .iter()
                    .try_fold(source, |from, &(start, end)| (start == from && routes.graph.contains_edge(start, end)).then_some(end))
                    .or_refuse("route steps follow graph edges end to end")?;
                Refused::unless(terminal == sink, "route ends at its goal")?;
                Refused::equal(steps.len(), routes.length.strict_cast::<usize>(), "route length equals the Dijkstra distance")?;
                Refused::near(*distance, f64::from(routes.length), 0.0, "route distance counts its unit steps")
            })?;
            Ok(digest(iter::repeat_n(routes.length.to_le_bytes(), routes.pairs.len())))
        },
    ))
    .chain(Case::new(
        iproduct!(Degree::VARIANTS, medium),
        |(&degree, count)| Id::new("max-flow", degree.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
        |(&degree, count)| Terminals {
            graph: network(degree.edges(count), |source, target| ((source + target) % 9).strict_cast::<u16>() + 1),
            supply: (0..TERMINALS).map(NodeIndex::new).collect(),
            demand: (count - TERMINALS..count).map(NodeIndex::new).collect(),
        },
        |terminals| maximum(&terminals.graph, &terminals.supply, &terminals.demand, |edge| PositiveFinite::from(*edge.weight())),
        |terminals, solved| {
            let Flow { cut, flows } = solved.as_ref().or_refuse("maximum refused the terminals")?;
            let graph = &terminals.graph;
            Refused::unless(cut.value > 0.0 && terminals.supply.is_subset(&cut.side) && terminals.demand.is_disjoint(&cut.side), "the cut separates the terminal sets")?;
            let bound = graph
                .edge_references()
                .filter(|edge| cut.side.contains(&edge.source()) != cut.side.contains(&edge.target()))
                .zip_longest(&cut.edges)
                .map(|pair| {
                    let (edge, &reported) = pair.both().or_refuse("the cut holds exactly the crossing edges")?;
                    Refused::unless(edge.id() == reported, "the cut holds exactly the crossing edges").map(|()| f64::from(*edge.weight()))
                })
                .sum::<Result<f64, Refused>>()?;
            let mut balances = vec![0.0_f64; graph.node_count()];
            flows.iter().try_for_each(|(&edge, &sent)| {
                let (source, target) = graph.edge_endpoints(edge).or_refuse("each flow belongs to a network edge")?;
                Refused::unless(sent.abs() <= f64::from(graph[edge]), "flow respects every capacity")?;
                balances[source.index()] += sent;
                balances[target.index()] -= sent;
                Ok::<_, Refused>(())
            })?;
            let terminal = |node: &NodeIndex| terminals.supply.contains(node) || terminals.demand.contains(node);
            Refused::unless(graph.node_indices().filter(|node| !terminal(node)).all(|node| balances[node.index()].abs() < 1.0e-9), "flow conserves interior mass")?;
            Refused::near(terminals.supply.iter().map(|node| balances[node.index()]).sum::<f64>(), bound, 1.0e-9, "supply equals the cut capacity")?;
            Refused::near(terminals.demand.iter().map(|node| balances[node.index()]).sum::<f64>(), -bound, 1.0e-9, "demand absorbs the cut capacity")?;
            Refused::near(cut.value, bound, 0.0, "reported value equals the crossing capacity")?;
            Ok(digest([bound.to_bits().to_le_bytes()]))
        },
    ))
}
