use core::hint::black_box;
use core::iter;
use std::collections::{BTreeMap, BTreeSet};

use indexmap::IndexMap;
use leiden_rs::LeidenConfig;
use petgraph::algo::dijkstra;
use petgraph::stable_graph::{EdgeReference, NodeIndex, StableUnGraph};
use petgraph::visit::{EdgeRef, IntoEdgeReferences as _};
use rasm_bench::{SeededRng, assert_digest, digest_chunks, must};
use rasm_network_analysis::{Catchment, Centrality, Flow, Reached, Route, catchment, communities, geodesic, maximum, route};
use typed_floats::tf64::PositiveFinite;

use super::{Case, prepared};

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
        let ring = (0..count).map(|node| (node, (node + 1) % count));
        let additional = match self {
            Self::Sparse => (0..count).flat_map(|node| [(node, (node + 7) % count), (node, (node + 23) % count)]).collect::<Vec<_>>(),
            Self::PowerLaw => {
                let mut generator = SeededRng::new(0x73EA);
                (3..count)
                    .scan(vec![0, 1, 2, 0, 1, 2], |stubs, node| {
                        let candidates = must(u64::try_from(stubs.len()));
                        let sample = |word: u64| stubs[must(usize::try_from(word % candidates))];
                        let available = |target: usize| target + 1 != node && (node + 1 != count || target != 0);
                        let first = must(generator.by_ref().map(sample).find(|&target| available(target)).ok_or("missing preferential attachment target"));
                        let second = must(generator.by_ref().map(sample).find(|&target| target != first && available(target)).ok_or("missing distinct preferential attachment target"));
                        stubs.extend([first, second, node, node, node, node]);
                        Some([(node, first), (node, second)])
                    })
                    .flatten()
                    .collect()
            }
        };
        Graph::from_edges(ring.chain(additional).map(|(source, target)| (NodeIndex::new(source), NodeIndex::new(target), 1)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn origins(count: usize) -> Vec<NodeIndex> { Vec::from_fn(8, |source| NodeIndex::new(source * count / 8)) }

fn one() -> PositiveFinite { PositiveFinite::from(1_u16) }

fn distance_reference(graph: &Graph, source: NodeIndex) -> Vec<u32> {
    let distances = dijkstra(graph, source, None, |_| 1_u32);
    graph.node_indices().map(|node| distances[&node]).collect()
}

fn dijkstra_case(shape: Shape, count: usize) -> Case {
    fn catchments<'graph>(graph: &'graph Graph, sources: &'graph [NodeIndex]) -> impl Iterator<Item = IndexMap<NodeIndex, Reached<EdgeReference<'graph, u16>>>> {
        sources.iter().map(move |&source| must(catchment(black_box(graph), source, |edge| PositiveFinite::from(*edge.weight()), |_, cost| cost, Catchment { .. })))
    }
    Case::new(format!("network/{}/dijkstra-8-origins/{count}", shape.label()), move || {
        let graph = shape.graph(count);
        let sources = origins(count);
        let expected = digest_chunks(sources.iter().flat_map(|&source| distance_reference(&graph, source).into_iter().map(|distance| f64::from(distance).to_le_bytes())));
        let reached = catchments(&graph, &sources).flat_map(|result| {
            assert_eq!(result.len(), count, "every connected network vertex must be reached");
            assert!(result.values().all(|reached| reached.distance.to_bits() == reached.extent.to_bits()), "unit cost and extent coincide for every reached vertex");
            graph.node_indices().map(|node| result[&node].distance.to_bits()).collect::<Vec<_>>()
        });
        must(assert_digest(expected, digest_chunks(reached.map(u64::to_le_bytes))));
        (
            expected,
            None,
            Box::new(move || {
                for result in catchments(&graph, &sources) {
                    drop(black_box(result));
                }
            }),
        )
    })
}

fn astar_case(shape: Shape, count: usize) -> Case {
    fn routes<'graph>(graph: &'graph Graph, pairs: &'graph [(NodeIndex, NodeIndex)], landmarks: &'graph [u32]) -> impl Iterator<Item = Route<EdgeReference<'graph, u16>>> {
        pairs.iter().map(move |&(source, sink)| {
            must(
                must(route(black_box(graph), source, |node| node == sink, |_| one(), |node| PositiveFinite::from(must(u16::try_from(landmarks[node.index()].abs_diff(landmarks[sink.index()]))))))
                    .ok_or("connected route absent"),
            )
        })
    }
    Case::new(format!("network/{}/astar-8-landmark-routes/{count}", shape.label()), move || {
        let graph = shape.graph(count);
        let pairs = origins(count).into_iter().map(|source| (source, NodeIndex::new((source.index() + count / 3) % count))).collect::<Vec<_>>();
        let landmarks = distance_reference(&graph, NodeIndex::new(0));
        let expected = digest_chunks(pairs.iter().map(|&(source, sink)| u64::from(distance_reference(&graph, source)[sink.index()]).to_le_bytes()));
        let searched = iter::zip(&pairs, routes(&graph, &pairs, &landmarks)).map(|(&(source, sink), found)| {
            let terminal = found.steps.iter().fold(source, |from, step| {
                assert_eq!(step.source(), from, "route must be contiguous");
                step.target()
            });
            assert_eq!(terminal, sink, "route must terminate at its requested destination");
            assert_eq!(found.distance.to_bits(), f64::from(must(u32::try_from(found.steps.len()))).to_bits(), "unit edge weights determine route length");
            must(u64::try_from(found.steps.len()))
        });
        must(assert_digest(expected, digest_chunks(searched.map(u64::to_le_bytes))));
        (
            expected,
            None,
            Box::new(move || {
                for found in routes(&graph, &pairs, &landmarks) {
                    drop(black_box(found));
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
        let mut paths = vec![0.0_f64; graph.node_count()];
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
                dependencies[before.index()] = (paths[before.index()] / paths[index]).mul_add(carried, dependencies[before.index()]);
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
        for (index, wanted_score) in expected.iter().enumerate() {
            let actual = &actual[&NodeIndex::new(index)];
            for (found, wanted) in [(actual.reach, wanted_score.reach), (actual.farness, wanted_score.farness), (actual.gravity, wanted_score.gravity), (actual.betweenness, wanted_score.betweenness)]
            {
                assert!((found - wanted).abs() <= 1.0e-8 * wanted.abs().max(1.0), "Brandes score at vertex {index} differs from independent shortest-path recurrence: {found} vs {wanted}");
            }
        }
        let checksum = digest_chunks(expected.iter().flat_map(|score| [score.reach, score.farness, score.gravity, score.betweenness].map(f64::to_le_bytes)));
        prepared(checksum, None, run)
    })
}

pub(super) fn cases() -> impl Iterator<Item = Case> {
    let flow_case = |shape: Shape, count: usize| {
        Case::new(format!("network/{}/dinic-multi-terminal/{count}", shape.label()), move || {
            let graph = shape.graph(count);
            let capacity = |edge: EdgeReference<'_, u16>| PositiveFinite::from(must(u16::try_from(1 + (edge.source().index() + edge.target().index()) % 9)));
            let supply = (0..16).map(NodeIndex::new).collect::<BTreeSet<_>>();
            let demand = (count - 16..count).map(NodeIndex::new).collect::<BTreeSet<_>>();
            let flow = must(maximum(&graph, &supply, &demand, capacity));
            let Flow { cut, flows } = &flow;
            assert!(cut.value > 0.0 && supply.is_subset(&cut.side) && demand.is_disjoint(&cut.side), "flow cut must separate the connected terminal sets");
            let crossing = graph.edge_references().filter(|edge| cut.side.contains(&edge.source()) != cut.side.contains(&edge.target())).collect::<Vec<_>>();
            assert_eq!(crossing.iter().map(EdgeRef::id).collect::<BTreeSet<_>>(), cut.edges, "reported cut must contain exactly crossing edges");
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
            prepared(digest_chunks([cut_capacity.to_le_bytes()]), None, run)
        })
    };
    let community_case = |shape: Shape, count: usize| {
        Case::new(format!("network/{}/leiden/{count}", shape.label()), move || {
            let graph = shape.graph(count);
            let config = LeidenConfig { seed: Some(0xA124), ..LeidenConfig::default() };
            let result = must(communities(&graph, &BTreeMap::new(), |_| one(), |_| one(), config.clone()));
            assert_eq!(result.membership.len(), count, "Leiden must assign every node");
            let mut membership = graph.node_indices().map(|node| (result.membership[&node], node)).collect::<Vec<_>>();
            membership.sort_unstable();
            let summaries = membership
                .chunk_by(|left, right| left.0 == right.0)
                .map(|group| {
                    let nodes = group.iter().map(|&(_, node)| node).collect::<Vec<_>>();
                    let degree = nodes.iter().map(|&node| graph.neighbors(node).count()).sum::<usize>();
                    let inside = nodes.iter().map(|&node| graph.neighbors(node).filter(|neighbor| result.membership[neighbor] == result.membership[&node]).count()).sum::<usize>() / 2;
                    (nodes, degree, inside)
                })
                .collect::<Vec<_>>();
            let edges = f64::from(must(u32::try_from(graph.edge_count())));
            let modularity = summaries
                .iter()
                .map(|(_, degree, inside)| {
                    let degree_fraction = f64::from(must(u32::try_from(*degree))) / (2.0 * edges);
                    degree_fraction.mul_add(-degree_fraction, f64::from(must(u32::try_from(*inside))) / edges)
                })
                .sum::<f64>();
            assert!((modularity - result.quality).abs() < 1.0e-8 && modularity > 0.0, "returned membership must have positive independently computed modularity");
            let groups = summaries.into_iter().map(|(nodes, _, _)| nodes).collect::<BTreeSet<_>>();
            let checksum = digest_chunks(
                groups.into_iter().flat_map(|nodes| iter::once(must(u64::try_from(nodes.len()))).chain(nodes.into_iter().map(|node| must(u64::try_from(node.index()))))).map(u64::to_le_bytes),
            );
            prepared(checksum, None, move || must(communities(black_box(&graph), &BTreeMap::new(), |_| one(), |_| one(), config.clone())))
        })
    };
    [1_000, 20_000].into_iter().flat_map(move |count| {
        [Shape::Sparse, Shape::PowerLaw]
            .into_iter()
            .flat_map(move |shape| [dijkstra_case(shape, count), astar_case(shape, count), brandes_case(shape, count), flow_case(shape, count), community_case(shape, count)])
    })
}
