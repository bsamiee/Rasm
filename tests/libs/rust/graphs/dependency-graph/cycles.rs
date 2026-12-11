use core::{assert_matches, iter};
use std::collections::BTreeSet;

use itertools::{Either, Itertools as _};
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _};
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
    iter::chain(&raw[min_pos..], &raw[..min_pos]).copied().collect()
}

fn brute_force_simple_cycles(graph: &StableDiGraph<(), ()>) -> BTreeSet<Vec<usize>> {
    fn dfs(graph: &StableDiGraph<(), ()>, start: usize, current: usize, path: &mut Vec<usize>, out: &mut BTreeSet<Vec<usize>>) {
        for next in graph.neighbors(NodeIndex::new(current)) {
            let next_id = next.index();
            match next_id.cmp(&start) {
                core::cmp::Ordering::Equal => {
                    out.insert(path.clone());
                }
                core::cmp::Ordering::Greater if !path.contains(&next_id) => {
                    path.push(next_id);
                    dfs(graph, start, next_id, path, out);
                    path.pop();
                }
                _ => (),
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
#[case::self_loop(1, &[(0, 0)], vec![vec![0]])]
#[case::three_cycle(3, &[(0, 1), (1, 2), (2, 0)], vec![vec![0, 1, 2]])]
#[case::two_disjoint_cyclic_sccs(5, &[(0, 1), (1, 0), (2, 3), (3, 4), (4, 2)], vec![vec![0, 1], vec![2, 3, 4]])]
fn evaluation_refuses_every_cyclic_component_with_closed_paths(#[case] count: usize, #[case] edges: &[(usize, usize)], #[case] expected: Vec<Vec<usize>>) {
    let mut graph = StableDiGraph::<(), ()>::new();
    let nodes: Vec<NodeIndex> = iter::repeat_with(|| graph.add_node(())).take(count).collect();
    graph.extend_with_edges(edges.iter().map(|&(source, target)| (nodes[source], nodes[target])));
    let outcome = evaluation(graph.clone());
    let Err(DependencyError::Cycle { paths }) = outcome else {
        assert_matches!(outcome, Err(DependencyError::Cycle { .. }), "cyclic graph must be refused");
        return;
    };
    let mut reported = BTreeSet::new();
    assert_eq!(paths.len().get(), expected.len(), "one reported cycle per cyclic SCC");
    for cycle in paths {
        let Either::Left(vertices) = cycle else {
            assert_matches!(cycle, Either::Left(_), "cycle reports concrete path");
            return;
        };
        reported.insert(vertices.iter().map(|node| node.index()).collect::<BTreeSet<_>>());
        for (source, target) in vertices.iter().circular_tuple_windows() {
            assert!(graph.contains_edge(*source, *target), "edge {source:?} -> {target:?} exists in graph");
        }
    }
    let expected = expected.into_iter().map(|members| members.into_iter().collect::<BTreeSet<_>>()).collect::<BTreeSet<_>>();
    assert_eq!(reported, expected, "every distinct cyclic component is reported");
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
    let members = |component: NodeIndex| dag[component].iter().copied().collect::<BTreeSet<_>>();
    let partition = dag.node_indices().map(members).collect::<BTreeSet<_>>();
    let first_pair = BTreeSet::from([first, second]);
    let second_pair = BTreeSet::from([third, fourth]);
    assert_eq!(partition, BTreeSet::from([first_pair.clone(), second_pair.clone()]), "precise strongly connected components");
    assert_eq!(
        dag.edge_references().map(|edge| (members(edge.source()), members(edge.target()), *edge.weight())).collect::<Vec<_>>(),
        vec![(first_pair, second_pair, cross)],
        "the cross edge retains its endpoints' components and ID",
    );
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
    #[strategy = (1_usize..=5).prop_flat_map(|count| (Just(count), proptest::collection::vec(proptest::bool::weighted(0.35), count * count)))] (count, adj): (usize, Vec<bool>),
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
    let found = cycles::simple(&graph).map(|cycle| canonical_cycle(&cycle)).sorted().collect_vec();
    let expected = brute_force_simple_cycles(&graph).into_iter().collect::<Vec<_>>();
    proptest::prop_assert_eq!(found, expected, "Johnson simple cycles match brute-force oracle");
}

#[property_test]
fn tear_preserves_edges_and_partitions_nodes_by_original_scc(
    #[strategy = (1_usize..=7).prop_flat_map(|count| (Just(count), proptest::collection::vec(proptest::option::weighted(0.3, 1_u32..100), count * count)))] (count, weights): (usize, Vec<Option<u32>>),
) {
    let mut graph = StableDiGraph::<(), u32>::new();
    let nodes: Vec<NodeIndex> = iter::repeat_with(|| graph.add_node(())).take(count).collect();
    for source in 0..count {
        for target in 0..count {
            if let Some(weight) = weights[source * count + target] {
                graph.add_edge(nodes[source], nodes[target], weight);
            }
        }
    }
    let stored = graph.edge_references().map(|edge| (edge.source(), edge.target(), *edge.weight())).sorted().collect_vec();
    let reachable = (0..count)
        .map(|source| {
            (0..count).fold(1_usize << source, |prior, _| {
                (0..count).filter(|&target| (0..count).any(|from| prior & (1 << from) != 0 && weights[from * count + target].is_some())).fold(prior, |held, target| held | (1 << target))
            })
        })
        .collect_vec();
    let expected = (0..count)
        .map(|source| (0..count).filter(|&target| reachable[source] & (1 << target) != 0 && reachable[target] & (1 << source) != 0).map(|target| nodes[target]).collect::<BTreeSet<_>>())
        .collect::<BTreeSet<_>>();
    let torn = cycles::tear(graph, |&cost| cost);
    let partitioned = torn.blocks.iter().map(|block| block.members.iter().copied().collect::<BTreeSet<_>>()).collect::<BTreeSet<_>>();
    proptest::prop_assert_eq!(torn.blocks.len(), expected.len(), "one block per SCC");
    proptest::prop_assert_eq!(partitioned, expected, "blocks equal mutual-reachability components");
    let restored =
        torn.evaluation.edge_references().map(|edge| (edge.source(), edge.target(), *edge.weight())).chain(torn.blocks.iter().flat_map(|block| block.torn.iter().copied())).sorted().collect_vec();
    proptest::prop_assert_eq!(restored, stored, "every weighted edge is either kept or torn");
    for block in &torn.blocks {
        let members: BTreeSet<NodeIndex> = block.members.iter().copied().collect();
        for &(source, target, _) in &block.torn {
            proptest::prop_assert!(members.contains(&source) && members.contains(&target), "every torn edge lies inside its SCC block");
        }
    }
}
