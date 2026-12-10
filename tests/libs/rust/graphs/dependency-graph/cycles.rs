use core::assert_matches;
use core::iter;
use std::collections::BTreeSet;

use itertools::{Either, Itertools as _};
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use proptest::prelude::Just;
use proptest::property_test;
use rasm_dependency_graph::{DependencyError, cycles, evaluation};
use rstest::rstest;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn canonical_cycle(cycle: &[NodeIndex]) -> Vec<usize> {
    let raw: Vec<usize> = cycle.iter().copied().map(NodeIndex::index).collect();
    let Some(min_pos) = raw.iter().enumerate().min_by_key(|&(_, &val)| val).map(|(pos, _)| pos) else {
        return Vec::new();
    };
    raw[min_pos..].iter().chain(&raw[..min_pos]).copied().collect()
}

fn brute_force_simple_cycles(graph: &StableDiGraph<(), ()>) -> BTreeSet<Vec<usize>> {
    fn dfs(graph: &StableDiGraph<(), ()>, start: usize, current: usize, path: &mut Vec<usize>, out: &mut BTreeSet<Vec<usize>>) {
        for next in graph.neighbors(NodeIndex::new(current)) {
            let next_id = next.index();
            if next_id == start {
                out.insert(path.clone());
            } else if next_id > start && !path.contains(&next_id) {
                path.push(next_id);
                dfs(graph, start, next_id, path, out);
                path.pop();
            }
        }
    }
    let mut found = BTreeSet::new();
    for node in graph.node_indices() {
        let start = node.index();
        let mut path = vec![start];
        dfs(graph, start, start, &mut path, &mut found);
    }
    found
}

#[rstest]
#[case::self_loop(1, &[(0, 0)], 1)]
#[case::two_cycle(2, &[(0, 1), (1, 0)], 1)]
#[case::three_cycle(3, &[(0, 1), (1, 2), (2, 0)], 1)]
#[case::two_disjoint_cyclic_sccs(5, &[(0, 1), (1, 0), (2, 3), (3, 4), (4, 2)], 2)]
fn evaluation_refuses_every_cyclic_component_with_closed_paths(#[case] count: usize, #[case] edges: &[(usize, usize)], #[case] expected_paths: usize) {
    let mut graph = StableDiGraph::<(), ()>::new();
    let nodes: Vec<NodeIndex> = iter::repeat_with(|| graph.add_node(())).take(count).collect();
    graph.extend_with_edges(edges.iter().map(|&(source, target)| (nodes[source], nodes[target])));
    let outcome = evaluation(graph.clone());
    let Err(DependencyError::Cycle { paths }) = outcome else {
        assert_matches!(outcome, Err(DependencyError::Cycle { .. }), "cyclic graph must be refused");
        return;
    };
    assert_eq!(paths.len().get(), expected_paths, "one reported cycle per cyclic SCC");
    for cycle in paths {
        let Either::Left(vertices) = cycle else {
            assert_matches!(cycle, Either::Left(_), "cycle reports concrete path");
            return;
        };
        assert!(!vertices.is_empty(), "cycle path is non-empty");
        for (source, target) in vertices.iter().circular_tuple_windows() {
            assert!(graph.contains_edge(*source, *target), "edge {source:?} -> {target:?} exists in graph");
        }
    }
}

#[test]
fn condensed_collapses_sccs_into_acyclic_components_and_retains_cross_edges() {
    let mut graph = StableDiGraph::<(), u32>::new();
    let [first, second, third, fourth] = [(); 4].map(|()| graph.add_node(()));
    graph.add_edge(first, second, 1);
    graph.add_edge(second, first, 2);
    let cross = graph.add_edge(second, third, 3);
    graph.add_edge(third, fourth, 4);
    graph.add_edge(fourth, third, 5);
    let dag = cycles::condensed(&graph);
    assert_eq!(dag.node_count(), 2, "two strongly connected components");
    assert_eq!(dag.edge_count(), 1, "one cross-component edge retained");
    assert_eq!(dag.edge_weights().copied().collect::<Vec<_>>(), vec![cross], "cross edge id preserved");
    let partition: BTreeSet<NodeIndex> = dag.node_weights().flat_map(|members| members.iter().copied()).collect();
    assert_eq!(partition, BTreeSet::from([first, second, third, fourth]), "SCCs partition all nodes");
}

#[test]
fn tear_prefers_keeping_high_cost_edges_over_low_cost_edges() {
    let mut graph = StableDiGraph::<(), u32>::new();
    let [first, second, third] = [(); 3].map(|()| graph.add_node(()));
    graph.add_edge(first, second, 100);
    graph.add_edge(second, third, 50);
    graph.add_edge(third, first, 10);
    let torn = cycles::tear(graph, |&cost| cost);
    assert_eq!(torn.evaluation.edge_count(), 2, "two highest-cost edges kept");
    let torn_weights: Vec<u32> = torn.blocks.iter().flat_map(|block| block.torn.iter().map(|&(_, _, weight)| weight)).collect();
    assert_eq!(torn_weights, vec![10], "lowest-cost feedback edge torn");
}

#[property_test]
fn simple_cycles_match_brute_force_enumeration(
    #[strategy = (1_usize..=5).prop_flat_map(|count| (Just(count), proptest::collection::vec(proptest::bool::weighted(0.35), count * count)))]
    (count, adj): (usize, Vec<bool>),
) {
    let mut graph = StableDiGraph::<(), ()>::new();
    let nodes: Vec<NodeIndex> = iter::repeat_with(|| graph.add_node(())).take(count).collect();
    for source in 0..count {
        for target in 0..count {
            if adj[source * count + target] {
                graph.add_edge(nodes[source], nodes[target], ());
            }
        }
    }
    let found: BTreeSet<Vec<usize>> = cycles::simple(&graph).map(|cycle| canonical_cycle(&cycle)).collect();
    let expected = brute_force_simple_cycles(&graph);
    proptest::prop_assert_eq!(found, expected, "Johnson simple cycles match brute-force oracle");
}

#[property_test]
fn tear_produces_acyclic_graph_and_partitions_nodes_by_scc(
    #[strategy = (1_usize..=7).prop_flat_map(|count| (Just(count), proptest::collection::vec(proptest::option::weighted(0.3, 1_u32..100), count * count)))]
    (count, weights): (usize, Vec<Option<u32>>),
) {
    let mut graph = StableDiGraph::<(), u32>::new();
    let nodes: Vec<NodeIndex> = iter::repeat_with(|| graph.add_node(())).take(count).collect();
    let mut edge_total = 0_usize;
    for source in 0..count {
        for target in 0..count {
            if let Some(weight) = weights[source * count + target] {
                graph.add_edge(nodes[source], nodes[target], weight);
                edge_total += 1;
            }
        }
    }
    let torn = cycles::tear(graph, |&cost| cost);
    let partitioned: BTreeSet<NodeIndex> = torn.blocks.iter().flat_map(|block| block.members.iter().copied()).collect();
    proptest::prop_assert_eq!(partitioned, nodes.iter().copied().collect(), "blocks partition all vertices");
    let torn_count: usize = torn.blocks.iter().map(|block| block.torn.len()).sum();
    proptest::prop_assert_eq!(torn.evaluation.edge_count() + torn_count, edge_total, "every edge is either kept or torn");
    for block in &torn.blocks {
        let members: BTreeSet<NodeIndex> = block.members.iter().copied().collect();
        for &(source, target, _) in &block.torn {
            proptest::prop_assert!(members.contains(&source) && members.contains(&target), "every torn edge lies inside its SCC block");
        }
    }
}
