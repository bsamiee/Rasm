use core::iter;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::OnceLock;

use itertools::{Itertools as _, iproduct, izip};
use leiden_rs::{LeidenConfig, QualityType};
use petgraph::algo::{dijkstra, dinics, maximum_matching};
use petgraph::graph::DiGraph;
use petgraph::stable_graph::{NodeIndex, StableDiGraph, StableUnGraph};
use petgraph::visit::{Bfs, EdgeRef, IntoEdgeReferences as _, Walker as _};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_network_analysis::{Cardinality, Catchment, Centrality, Communities, Flow, Route, catchment, communities, geodesic, matching, maximum, min_cut, route};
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
    fn edges(self, count: usize) -> Vec<(usize, usize)> {
        let ring = (0..count).map(|node| (node, (node + 1) % count));
        match self {
            Self::Sparse => ring.chain((0..count).flat_map(|node| [(node, (node + 7) % count), (node, (node + 23) % count)])).collect(),
            Self::PowerLaw => {
                let mut generator = ChaCha8Rng::seed_from_u64(SEED);
                ring.chain(
                    (3..count)
                        .scan(vec![0, 1, 2, 0, 1, 2], |stubs, node| {
                            let available = |target: usize| target + 1 != node && (node + 1 != count || target != 0);
                            let mut drawn = iter::repeat_with(|| stubs[generator.random_range(0..stubs.len())]);
                            let first = drawn.by_ref().find(|&target| available(target))?;
                            let second = drawn.find(|&target| target != first && available(target))?;
                            stubs.extend([first, second, node, node, node, node]);
                            Some([(node, first), (node, second)])
                        })
                        .flatten(),
                )
                .collect()
            }
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED: u64 = 0x73EA;
const UNIT: PositiveFinite = as_const!(PositiveFinite, 1.0);
const PAIR: f64 = 0.5;
const RESOLUTION: f64 = 0.5;
const QUERIES: usize = 32;
const CLIQUE: usize = 10;
const TERMINALS: usize = 16;

// --- [MODELS] --------------------------------------------------------------------------

struct Centralities {
    expected: Vec<Centrality>,
    graph: StableUnGraph<(), u16>,
}

impl Centralities {
    fn new(degree: Degree, count: usize) -> Self {
        let graph = network(&degree.edges(count), |_, _| 1);
        Self { expected: brandes(&graph), graph }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [200, 20_000];
        iproduct!(Degree::VARIANTS, SIZES).map(|(&degree, count)| {
            Case::new(
                Id::new("centrality", degree.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::new(degree, count),
                |centralities| geodesic(&centralities.graph, centralities.graph.node_indices(), |_| UNIT, |_, cost| cost, |_| UNIT, f64::recip, Catchment { .. }),
                |centralities, scored| {
                    let scores = scored.as_ref().or_refuse("geodesic refused the network")?;
                    Refused::equal(scores.len(), centralities.expected.len(), "every node holds a score")?;
                    iter::zip(scores.values(), &centralities.expected).try_for_each(|(found, wanted)| {
                        [(found.reach, wanted.reach), (found.farness, wanted.farness), (found.gravity, wanted.gravity), (found.betweenness, wanted.betweenness)]
                            .into_iter()
                            .try_for_each(|(actual, expected)| Refused::near(actual, expected, 1.0e-8 * expected.abs().max(1.0), "score equals the independent Brandes recurrence"))
                    })?;
                    Ok(digest(centralities.expected.iter().flat_map(|score| [score.reach, score.farness, score.gravity, score.betweenness]).map(|value| value.to_bits().to_le_bytes())))
                },
            )
            .pooled()
        })
    }
}

struct Grid {
    graph: &'static StableDiGraph<(), ()>,
    columns: usize,
}

impl Grid {
    fn graph(rows: usize, columns: usize) -> StableDiGraph<(), ()> {
        let node = |row: usize, column: usize| NodeIndex::new(row * columns + column);
        StableDiGraph::from_edges(iproduct!(0..rows, 0..columns).flat_map(|(row, column)| {
            [(row + 1 < rows).then_some((node(row, column), node(row + 1, column))), (column + 1 < columns).then_some((node(row, column), node(row, column + 1)))].into_iter().flatten()
        }))
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [(usize, usize); 2] = [(25, 40), (250, 400)];
        static GRAPHS: [OnceLock<StableDiGraph<(), ()>>; SIZES.len()] = [const { OnceLock::new() }; SIZES.len()];
        iter::zip(SIZES, &GRAPHS).map(|((rows, columns), graph)| {
            let count = (rows * columns).strict_cast::<u64>();
            Case::new(
                Id::new("catchment", "grid", Size::new(count, "nodes")),
                Throughput::Elements(count),
                move || Self { graph: graph.get_or_init(|| Self::graph(rows, columns)), columns },
                |grid| catchment(grid.graph, NodeIndex::new(0), |_| UNIT, |_, cost| cost, Catchment { .. }),
                |grid, reached| {
                    let reached = reached.as_ref().or_refuse("catchment refused the origin")?;
                    Refused::equal(reached.len(), grid.graph.node_count(), "every grid node is reached")?;
                    reached.iter().try_for_each(|(node, reach)| {
                        let (row, column) = (node.index() / grid.columns, node.index() % grid.columns);
                        let paths = binomial(row, column);
                        Refused::near(reach.distance, f64::from((row + column).strict_cast::<u32>()), 0.0, "distance equals the grid walk length")?;
                        Refused::near(reach.paths, paths, 1.0e-9 * paths, "path count equals the binomial coefficient")
                    })?;
                    Ok(digest(reached.iter().map(|(node, reach)| [node.index().strict_cast::<u64>(), reach.distance.to_bits()]).sorted_unstable().flatten().map(u64::to_le_bytes)))
                },
            )
            .concurrent()
        })
    }
}

struct Routes {
    landmark: Vec<u16>,
    lengths: Vec<u32>,
    pairs: Vec<(NodeIndex, NodeIndex)>,
    graph: StableUnGraph<(), u16>,
}

impl Routes {
    fn new(count: usize) -> Self {
        let graph = network(&Degree::Sparse.edges(count), |_, _| 1);
        let from = |source: NodeIndex, sink: Option<NodeIndex>| dijkstra(&graph, source, sink, |_| 1_u32);
        let landmark = from(NodeIndex::new(0), None);
        let pairs = (0..QUERIES).map(|query| query * count / QUERIES).map(|source| (NodeIndex::new(source), NodeIndex::new((source + count / 3) % count))).collect::<Vec<_>>();
        Self {
            landmark: graph.node_indices().map(|node| must(u16::try_from(landmark[&node]))).collect(),
            lengths: pairs.iter().map(|&(source, sink)| from(source, Some(sink))[&sink]).collect(),
            pairs,
            graph,
        }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [1_000, 100_000];
        SIZES.into_iter().map(|count| {
            Case::new(
                Id::new("route", "landmarks", Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(QUERIES.strict_cast::<u64>()),
                move || Self::new(count),
                |routes| {
                    routes
                        .pairs
                        .iter()
                        .map(|&(source, sink)| {
                            route(&routes.graph, source, |node| node == sink, |_| UNIT, |node| PositiveFinite::from(routes.landmark[node.index()].abs_diff(routes.landmark[sink.index()])))
                                .map(|found| found.map(|Route { distance, steps }| Route { distance, steps: steps.into_iter().map(|step| (step.source(), step.target())).collect::<Vec<_>>() }))
                        })
                        .collect::<Vec<_>>()
                },
                |routes, found| {
                    Refused::equal(found.len(), routes.pairs.len(), "one answer per query")?;
                    izip!(found, &routes.pairs, &routes.lengths).try_for_each(|(answer, &(source, sink), &length)| {
                        let Route { distance, steps } = answer.as_ref().or_refuse("route refused its source")?.as_ref().or_refuse("connected route absent")?;
                        let terminal = steps
                            .iter()
                            .try_fold(source, |from, &(start, end)| (start == from && routes.graph.contains_edge(start, end)).then_some(end))
                            .or_refuse("route steps follow graph edges end to end")?;
                        Refused::unless(terminal == sink, "route ends at its goal")?;
                        Refused::equal(steps.len(), length.strict_cast::<usize>(), "route length equals the Dijkstra distance")?;
                        Refused::near(*distance, f64::from(length), 0.0, "route distance counts its unit steps")
                    })?;
                    Ok(digest(routes.lengths.iter().map(|length| length.to_le_bytes())))
                },
            )
            .concurrent()
        })
    }
}

struct Terminals {
    graph: StableUnGraph<(), u16>,
    supply: BTreeSet<NodeIndex>,
    demand: BTreeSet<NodeIndex>,
}

impl Terminals {
    fn new(degree: Degree, count: usize) -> Self {
        Self { graph: network(&degree.edges(count), capacity), supply: (0..TERMINALS).map(NodeIndex::new).collect(), demand: (count - TERMINALS..count).map(NodeIndex::new).collect() }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [200, 20_000];
        iproduct!(Degree::VARIANTS, SIZES).map(|(&degree, count)| {
            Case::new(
                Id::new("max-flow", degree.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::new(degree, count),
                |terminals| maximum(&terminals.graph, &terminals.supply, &terminals.demand, |edge| PositiveFinite::from(*edge.weight())),
                |terminals, solved| {
                    let Flow { cut, flows } = solved.as_ref().or_refuse("maximum refused the terminals")?;
                    let graph = &terminals.graph;
                    let crossing = graph
                        .edge_references()
                        .filter(|edge| cut.side.contains(&edge.source()) != cut.side.contains(&edge.target()))
                        .map(|edge| (edge.id(), f64::from(*edge.weight())))
                        .collect::<Vec<_>>();
                    let bound = crossing.iter().map(|&(_, held)| held).sum::<f64>();
                    let balances = graph.edge_references().fold(vec![0.0_f64; graph.node_count()], |balances, edge| {
                        let sent = flows.get(&edge.id()).copied().unwrap_or_default();
                        let [source, target] = [edge.source().index(), edge.target().index()];
                        let [left, right] = [balances[source] + sent, balances[target] - sent];
                        placed(placed(balances, source, left), target, right)
                    });
                    let terminal = |node: &NodeIndex| terminals.supply.contains(node) || terminals.demand.contains(node);
                    Refused::unless(cut.value > 0.0 && terminals.supply.is_subset(&cut.side) && terminals.demand.is_disjoint(&cut.side), "the cut separates the terminal sets")?;
                    Refused::unless(crossing.iter().map(|&(edge, _)| edge).eq(cut.edges.iter().copied()), "the cut holds exactly the crossing edges")?;
                    Refused::unless(graph.edge_references().all(|edge| flows.get(&edge.id()).is_none_or(|sent| sent.abs() <= f64::from(*edge.weight()))), "flow respects every capacity")?;
                    Refused::unless(graph.node_indices().filter(|node| !terminal(node)).all(|node| balances[node.index()].abs() < 1.0e-9), "flow conserves interior mass")?;
                    Refused::near(terminals.supply.iter().map(|node| balances[node.index()]).sum::<f64>(), bound, 1.0e-9, "supply equals the cut capacity")?;
                    Refused::near(terminals.demand.iter().map(|node| balances[node.index()]).sum::<f64>(), -bound, 1.0e-9, "demand absorbs the cut capacity")?;
                    Refused::near(cut.value, bound, 0.0, "reported value equals the crossing capacity")?;
                    Ok(digest([bound.to_bits().to_le_bytes()]))
                },
            )
            .concurrent()
        })
    }
}

struct Pairing {
    size: usize,
    graph: StableUnGraph<(), u16>,
}

impl Pairing {
    fn new(count: usize) -> Self {
        let graph = network(&Degree::PowerLaw.edges(count), |_, _| 1);
        Self { size: maximum_matching(&graph).len(), graph }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [20, 2_000];
        SIZES.into_iter().map(|count| {
            Case::new(
                Id::new("matching", Degree::PowerLaw.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::new(count),
                |pairing| matching(&pairing.graph, |_| 1, Cardinality::Maximum),
                |pairing, matched| {
                    let edges = matched.as_ref().or_refuse("matching refused the network")?;
                    let ends = edges.iter().map(|&edge| pairing.graph.edge_endpoints(edge)).collect::<Option<Vec<_>>>().or_refuse("matched edge absent from the network")?;
                    Refused::equal(edges.len(), pairing.size, "matching is as large as the blossom reference")?;
                    Refused::unless(ends.iter().flat_map(|&ends| <[NodeIndex; 2]>::from(ends)).all_unique(), "matched edges share no node")?;
                    Ok(digest([edges.len().to_le_bytes()]))
                },
            )
            .concurrent()
        })
    }
}

struct Partition {
    value: u32,
    graph: StableUnGraph<(), u16>,
}

impl Partition {
    fn new(count: usize) -> Self {
        let graph = network(&Degree::PowerLaw.edges(count), capacity);
        let doubled = DiGraph::<(), u32>::from_edges(graph.edge_references().flat_map(|edge| {
            let [source, target] = [edge.source(), edge.target()].map(|node| node.index().strict_cast::<u32>());
            [(source, target, u32::from(*edge.weight())), (target, source, u32::from(*edge.weight()))]
        }));
        Self { value: must((1..count).map(|sink| dinics(&doubled, NodeIndex::new(0), NodeIndex::new(sink)).0).min().ok_or("network holds a second node")), graph }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [20, 2_000];
        SIZES.into_iter().map(|count| {
            Case::new(
                Id::new("min-cut", Degree::PowerLaw.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::new(count),
                |partition| min_cut(&partition.graph, |edge| PositiveFinite::from(*edge.weight())),
                |partition, found| {
                    let cut = found.as_ref().or_refuse("min_cut found no cut")?;
                    let crossing = partition.graph.edge_references().filter(|edge| cut.side.contains(&edge.source()) != cut.side.contains(&edge.target())).collect::<Vec<_>>();
                    Refused::unless(!cut.side.is_empty() && cut.side.len() < partition.graph.node_count(), "the cut splits the network")?;
                    Refused::unless(crossing.iter().map(EdgeRef::id).eq(cut.edges.iter().copied()), "the cut holds exactly the crossing edges")?;
                    Refused::near(crossing.iter().map(|edge| f64::from(*edge.weight())).sum::<f64>(), cut.value, 0.0, "cut value equals its crossing capacity")?;
                    Refused::near(cut.value, f64::from(partition.value), 0.0, "cut value equals the least terminal max flow")?;
                    Ok(digest([partition.value.to_le_bytes()]))
                },
            )
            .concurrent()
        })
    }
}

struct Cliques {
    graph: StableUnGraph<(), u16>,
    planted: BTreeSet<BTreeSet<usize>>,
}

impl Cliques {
    fn new(count: usize) -> Self {
        let cliques = count / CLIQUE;
        let members = |clique: usize| clique * CLIQUE..(clique + 1) * CLIQUE;
        let edges =
            (0..cliques).flat_map(|clique| members(clique).array_combinations::<2>().map(<(usize, usize)>::from).chain([(clique * CLIQUE, ((clique + 1) % cliques) * CLIQUE + 1)])).collect::<Vec<_>>();
        Self { graph: network(&edges, |_, _| 1), planted: (0..cliques).map(|clique| members(clique).collect()).collect() }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [200, 20_000];
        SIZES.into_iter().map(|count| {
            Case::new(
                Id::new("leiden", "planted-cliques", Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::new(count),
                |cliques| {
                    communities(&cliques.graph, &BTreeMap::new(), |_| UNIT, |_| UNIT, LeidenConfig { resolution: RESOLUTION, seed: Some(SEED), quality: QualityType::CPM, ..LeidenConfig::default() })
                },
                |cliques, found| {
                    let Communities { membership, .. } = found.as_ref().or_refuse("leiden refused the network")?;
                    let recovered = membership.iter().map(|(node, &community)| (community, node.index())).into_grouping_map().collect::<BTreeSet<_>>().into_values().collect::<BTreeSet<_>>();
                    Refused::unless(recovered == cliques.planted, "each community is one planted clique")?;
                    Ok(digest([recovered.len().to_le_bytes()]))
                },
            )
            .pooled()
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn network(edges: &[(usize, usize)], weight: impl Fn(usize, usize) -> u16) -> StableUnGraph<(), u16> {
    StableUnGraph::from_edges(edges.iter().map(|&(source, target)| (NodeIndex::new(source), NodeIndex::new(target), weight(source, target))))
}

fn capacity(source: usize, target: usize) -> u16 { ((source + target) % 9).strict_cast::<u16>() + 1 }

fn binomial(rows: usize, columns: usize) -> f64 { (1..=rows).fold(1.0, |product, step| product * f64::from((columns + step).strict_cast::<u32>()) / f64::from(step.strict_cast::<u32>())) }

fn placed<T>(mut slots: Vec<T>, index: usize, value: T) -> Vec<T> {
    slots[index] = value;
    slots
}

fn brandes(graph: &StableUnGraph<(), u16>) -> Vec<Centrality> {
    let count = graph.node_count();
    let reach = f64::from((count - 1).strict_cast::<u32>());
    graph.node_indices().fold(vec![Centrality::default(); count], |totals, origin| {
        let order = Bfs::new(graph, origin).iter(graph).collect::<Vec<_>>();
        let distances = &order.iter().skip(1).fold(placed(vec![u32::MAX; count], origin.index(), 0), |distances, &node| {
            let nearest = graph.neighbors(node).map(|neighbor| distances[neighbor.index()]).min().map_or(u32::MAX, |before| before.saturating_add(1));
            placed(distances, node.index(), nearest)
        });
        let preceding = |node: NodeIndex| graph.neighbors(node).filter(move |neighbor| distances[neighbor.index()].saturating_add(1) == distances[node.index()]);
        let paths = &order.iter().skip(1).fold(placed(vec![0.0_f64; count], origin.index(), 1.0), |paths, &node| {
            let total = preceding(node).map(|before| paths[before.index()]).sum::<f64>();
            placed(paths, node.index(), total)
        });
        let dependencies = order.iter().skip(1).rev().fold(vec![0.0_f64; count], |dependencies, &node| {
            let carried = dependencies[node.index()] + PAIR;
            preceding(node).fold(dependencies, |shares, before| {
                let share = (paths[before.index()] / paths[node.index()]).mul_add(carried, shares[before.index()]);
                placed(shares, before.index(), share)
            })
        });
        let own = Centrality {
            reach,
            farness: order.iter().map(|node| f64::from(distances[node.index()])).sum(),
            gravity: order.iter().skip(1).map(|node| f64::from(distances[node.index()]).recip()).sum(),
            ..Centrality::default()
        };
        iter::zip(totals, dependencies)
            .enumerate()
            .map(|(index, (total, dependency))| total + if index == origin.index() { own } else { Centrality { betweenness: dependency, ..Centrality::default() } })
            .collect()
    })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Centralities::cases().chain(Grid::cases()).chain(Routes::cases()).chain(Terminals::cases()).chain(Pairing::cases()).chain(Partition::cases()).chain(Cliques::cases())
}
