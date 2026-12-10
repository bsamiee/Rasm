use core::hint::black_box;
use core::iter;
use std::collections::{BTreeMap, BTreeSet};

use leiden_rs::LeidenConfig;
use petgraph::algo::dijkstra;
use petgraph::stable_graph::{NodeIndex, StableUnGraph};
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _};
use rasm_bench::{SeededRng, assert_digest, must};
use rasm_network_analysis::{Catchment, Centrality, Flow, catchment, communities, geodesic, maximum, route};
use typed_floats::tf64::PositiveFinite;

use super::{Case, fingerprint, prepared};

// --- [TYPES] ---------------------------------------------------------------------------

type Graph = StableUnGraph<(), u16>;

#[derive(Debug, Clone, Copy)]
enum Shape {
    Sparse,
    PowerLaw,
}

impl Shape {
    const fn label(self) -> &'static str {
        match self {
            Self::Sparse => "sparse",
            Self::PowerLaw => "power-law",
        }
    }

    fn graph(self, count: usize) -> Graph {
        let mut graph = Graph::with_capacity(count, count * 3);
        for () in iter::repeat_n((), count) {
            graph.add_node(());
        }
        for node in 0..count {
            graph.add_edge(NodeIndex::new(node), NodeIndex::new((node + 1) % count), 1);
        }
        match self {
            Self::Sparse =>
                for node in 0..count {
                    graph.add_edge(NodeIndex::new(node), NodeIndex::new((node + 7) % count), 1);
                    graph.add_edge(NodeIndex::new(node), NodeIndex::new((node + 23) % count), 1);
                },
            Self::PowerLaw => {
                let mut rng = SeededRng::new(0x73EA);
                let mut stubs = vec![0, 1, 2, 0, 1, 2];
                for node in 3..count {
                    let candidates = stubs.len();
                    let preceding = node - 1;
                    let sample = |word: u64| stubs[must(usize::try_from(word % must(u64::try_from(candidates))))];
                    let selected = rng.by_ref().map(sample).find(|&target| target != preceding);
                    let first = must(selected.ok_or("missing preferential attachment target"));
                    let second = must(rng.by_ref().map(sample).find(|&target| target != first && target != preceding).ok_or("missing distinct preferential attachment target"));
                    for target in [first, second] {
                        if !graph.contains_edge(NodeIndex::new(node), NodeIndex::new(target)) {
                            graph.add_edge(NodeIndex::new(node), NodeIndex::new(target), 1);
                        }
                    }
                    stubs.extend([first, second, node, node]);
                }
            }
        }
        graph
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn origins(count: usize) -> Vec<NodeIndex> { (0..8).map(|source| NodeIndex::new(source * count / 8)).collect() }

fn one() -> PositiveFinite { PositiveFinite::from(1_u16) }

fn distance_reference(graph: &Graph, source: NodeIndex) -> Vec<u32> {
    let distances = dijkstra(graph, source, None, |_| 1_u32);
    graph.node_indices().map(|node| distances[&node]).collect()
}

fn dijkstra_case(shape: Shape, count: usize) -> Case {
    Case::new(format!("network/{}/dijkstra-8-origins/{count}", shape.label()), move || {
        let graph = shape.graph(count);
        let sources = origins(count);
        let expected = fingerprint(sources.iter().flat_map(|&source| distance_reference(&graph, source).into_iter().map(|distance| f64::from(distance).to_bits())));
        let reached = sources.iter().flat_map(|&source| {
            let result = must(catchment(&graph, source, |edge| PositiveFinite::from(*edge.weight()), |_, cost| cost, Catchment { .. }));
            assert_eq!(result.len(), count, "every connected network vertex must be reached");
            graph.node_indices().map(|node| result[&node].distance.to_bits()).collect::<Vec<_>>()
        });
        must(assert_digest(expected, fingerprint(reached)));
        (
            expected,
            None,
            Box::new(move || {
                for &source in &sources {
                    drop(black_box(must(catchment(black_box(&graph), source, |edge| PositiveFinite::from(*edge.weight()), |_, cost| cost, Catchment { .. }))));
                }
            }),
        )
    })
}

fn astar_case(shape: Shape, count: usize) -> Case {
    Case::new(format!("network/{}/astar-8-landmark-routes/{count}", shape.label()), move || {
        let graph = shape.graph(count);
        let routes = origins(count).into_iter().map(|source| (source, NodeIndex::new((source.index() + count / 3) % count))).collect::<Vec<_>>();
        let landmarks = distance_reference(&graph, NodeIndex::new(0));
        let expected = fingerprint(routes.iter().map(|&(source, sink)| u64::from(distance_reference(&graph, source)[sink.index()])));
        let searched = routes.iter().map(|&(source, sink)| {
            let found = must(
                must(route(&graph, source, |node| node == sink, |_| one(), |node| PositiveFinite::from(must(u16::try_from(landmarks[node.index()].abs_diff(landmarks[sink.index()]))))))
                    .ok_or("connected route absent"),
            );
            let terminal = found.steps.iter().fold(source, |from, step| {
                assert_eq!(step.source(), from, "route must be contiguous");
                step.target()
            });
            assert_eq!(terminal, sink, "route must terminate at its requested destination");
            assert_eq!(found.distance.to_bits(), f64::from(must(u32::try_from(found.steps.len()))).to_bits(), "unit edge weights determine route length");
            must(u64::try_from(found.steps.len()))
        });
        must(assert_digest(expected, fingerprint(searched)));
        (
            expected,
            None,
            Box::new(move || {
                for &(source, sink) in &routes {
                    drop(black_box(must(route(
                        black_box(&graph),
                        source,
                        |node| node == sink,
                        |_| one(),
                        |node| PositiveFinite::from(must(u16::try_from(landmarks[node.index()].abs_diff(landmarks[sink.index()])))),
                    ))));
                }
            }),
        )
    })
}

fn brandes_reference(graph: &Graph, sources: &[NodeIndex]) -> Vec<Centrality> {
    let mut total = vec![Centrality::default(); graph.node_count()];
    for &source in sources {
        let distances = distance_reference(graph, source);
        let mut order = graph.node_indices().collect::<Vec<_>>();
        order.sort_unstable_by_key(|node| (distances[node.index()], node.index()));
        let mut paths = vec![0.0; graph.node_count()];
        paths[source.index()] = 1.0;
        let distances = &distances;
        let preceding = |node: NodeIndex| graph.neighbors(node).filter(move |neighbor| distances[neighbor.index()] + 1 == distances[node.index()]);
        for &node in order.iter().skip(1) {
            paths[node.index()] = preceding(node).map(|before| paths[before.index()]).sum();
        }
        let mut dependencies = vec![0.0; graph.node_count()];
        for &node in order.iter().skip(1).rev() {
            let index = node.index();
            let carried = dependencies[index] + if sources.contains(&node) { 0.5 } else { 1.0 };
            for before in preceding(node) {
                dependencies[before.index()] += paths[before.index()] / paths[index] * carried;
            }
            total[index].betweenness += dependencies[index];
        }
        total[source.index()].reach = f64::from(must(u32::try_from(graph.node_count() - 1)));
        total[source.index()].farness = distances.iter().map(|&distance| f64::from(distance)).sum();
        total[source.index()].gravity = distances.iter().filter(|&&distance| distance != 0).map(|&distance| f64::from(distance).recip()).sum();
    }
    total
}

fn brandes_case(shape: Shape, count: usize) -> Case {
    Case::new(format!("network/{}/brandes-8-origins/{count}", shape.label()), move || {
        let graph = shape.graph(count);
        let sources = origins(count);
        let expected = brandes_reference(&graph, &sources);
        let run = move || must(geodesic(black_box(&graph), &sources, |_| one(), |_, cost| cost, |_| one(), f64::recip, Catchment { .. }));
        let actual = run();
        assert_eq!(actual.len(), count, "Brandes produces scores for every node");
        for (index, expected) in expected.iter().enumerate() {
            let actual = &actual[&NodeIndex::new(index)];
            for (found, wanted) in [(actual.reach, expected.reach), (actual.farness, expected.farness), (actual.gravity, expected.gravity), (actual.betweenness, expected.betweenness)] {
                assert!((found - wanted).abs() <= 1.0e-8 * wanted.abs().max(1.0), "Brandes score at vertex {index} differs from independent shortest-path recurrence: {found} vs {wanted}");
            }
        }
        let checksum = fingerprint(expected.iter().flat_map(|score| [score.reach.to_bits(), score.farness.to_bits(), score.betweenness.to_bits()]));
        prepared(checksum, None, run)
    })
}

fn flow_case(shape: Shape, count: usize) -> Case {
    Case::new(format!("network/{}/dinic-multi-terminal/{count}", shape.label()), move || {
        let graph = shape.graph(count);
        let capacity = |edge: petgraph::stable_graph::EdgeReference<'_, u16>| PositiveFinite::from(must(u16::try_from(1 + (edge.source().index() + edge.target().index()) % 9)));
        let supply = (0..16).map(NodeIndex::new).collect::<BTreeSet<_>>();
        let demand = (count - 16..count).map(NodeIndex::new).collect::<BTreeSet<_>>();
        let flow = must(maximum(&graph, &supply, &demand, capacity));
        let Flow { cut, flows } = &flow;
        assert!(cut.value > 0.0 && supply.is_subset(&cut.side) && demand.is_disjoint(&cut.side), "flow cut must separate the connected terminal sets");
        let crossing = graph.edge_references().filter(|edge| cut.side.contains(&edge.source()) != cut.side.contains(&edge.target())).collect::<Vec<_>>();
        assert_eq!(crossing.iter().map(|edge| edge.id()).collect::<BTreeSet<_>>(), cut.edges, "reported cut must contain exactly crossing edges");
        let cut_capacity = crossing.into_iter().map(|edge| capacity(edge).get()).sum::<f64>();
        let mut balances = vec![0.0; count];
        for edge in graph.edge_references() {
            let net = flows.get(&edge.id()).copied().unwrap_or_default();
            assert!(net.abs() <= capacity(edge).get(), "flow must respect edge capacity");
            balances[edge.source().index()] += net;
            balances[edge.target().index()] -= net;
        }
        assert!(graph.node_indices().filter(|node| !supply.contains(node) && !demand.contains(node)).all(|node| balances[node.index()].abs() < 1.0e-9), "flow must conserve interior mass");
        assert!((supply.iter().map(|node| balances[node.index()]).sum::<f64>() - cut_capacity).abs() < 1.0e-9, "feasible supply equal to cut capacity proves optimal max flow");
        assert!((demand.iter().map(|node| balances[node.index()]).sum::<f64>() + cut_capacity).abs() < 1.0e-9, "flow must meet terminal demand");
        assert_eq!(cut.value.to_bits(), cut_capacity.to_bits(), "reported Dinic value must match independently certified capacity");
        let run = move || must(maximum(black_box(&graph), &supply, &demand, capacity));
        prepared(fingerprint([cut_capacity.to_bits()]), None, run)
    })
}

fn community_case(shape: Shape, count: usize) -> Case {
    Case::new(format!("network/{}/leiden/{count}", shape.label()), move || {
        let graph = shape.graph(count);
        let config = LeidenConfig { seed: Some(0xA124), ..LeidenConfig::default() };
        let result = must(communities(&graph, &BTreeMap::new(), |_| one(), |_| one(), config.clone()));
        assert_eq!(result.membership.len(), count, "Leiden must assign every node");
        let mut summaries = BTreeMap::<usize, (Vec<usize>, usize, usize)>::new();
        for node in graph.node_indices() {
            let group = summaries.entry(result.membership[&node]).or_default();
            group.0.push(node.index());
            group.1 += graph.neighbors(node).count();
        }
        for edge in graph.edge_references() {
            let label = result.membership[&edge.source()];
            if label == result.membership[&edge.target()] {
                summaries.entry(label).or_default().2 += 1;
            }
        }
        let edges = f64::from(must(u32::try_from(graph.edge_count())));
        let modularity = summaries.values().map(|(_, degree, inside)| f64::from(must(u32::try_from(*inside))) / edges - (f64::from(must(u32::try_from(*degree))) / (2.0 * edges)).powi(2)).sum::<f64>();
        assert!((modularity - result.quality).abs() < 1.0e-8 && modularity > 0.0, "returned membership must have positive independently computed modularity");
        let groups = summaries.into_values().map(|(nodes, _, _)| nodes).collect::<BTreeSet<_>>();
        let checksum = fingerprint(groups.into_iter().flat_map(|nodes| iter::once(must(u64::try_from(nodes.len()))).chain(nodes.into_iter().map(|node| must(u64::try_from(node))))));
        prepared(checksum, None, move || must(communities(black_box(&graph), &BTreeMap::new(), |_| one(), |_| one(), config.clone())))
    })
}

pub(super) fn cases() -> impl Iterator<Item = Case> {
    [1_000, 20_000].into_iter().flat_map(|count| {
        [Shape::Sparse, Shape::PowerLaw]
            .into_iter()
            .flat_map(move |shape| [dijkstra_case(shape, count), astar_case(shape, count), brandes_case(shape, count), flow_case(shape, count), community_case(shape, count)])
    })
}
