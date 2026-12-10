use core::iter;
use std::collections::BTreeSet;

use nonempty_collections::nev;
use petgraph::Direction;
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use proptest::property_test;
use rasm_dependency_graph::{evaluation, layers, redundant, topological};
use rstest::rstest;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn reachability(graph: &StableDiGraph<(), ()>) -> BTreeSet<(NodeIndex, NodeIndex)> {
    let nodes: Vec<NodeIndex> = graph.node_indices().collect();
    let mut pairs = BTreeSet::new();
    for &start in &nodes {
        let mut stack: Vec<NodeIndex> = graph.neighbors_directed(start, Direction::Outgoing).collect();
        let mut seen = BTreeSet::new();
        while let Some(next) = stack.pop() {
            if seen.insert(next) {
                pairs.insert((start, next));
                stack.extend(graph.neighbors_directed(next, Direction::Outgoing));
            }
        }
    }
    pairs
}

#[rstest]
#[case::empty(0, &[], vec![], vec![])]
#[case::singleton(1, &[], vec![vec![0]], vec![vec![0]])]
#[case::disconnected(3, &[], vec![vec![0, 1, 2]], vec![vec![0, 1, 2]])]
#[case::diamond(4, &[(0, 1), (0, 2), (1, 3), (2, 3)], vec![vec![0], vec![1, 2], vec![3]], vec![vec![3], vec![1, 2], vec![0]])]
fn layers_group_activities_by_longest_predecessor_chain(
    #[case] count: usize,
    #[case] edges: &[(usize, usize)],
    #[case] expected_out: Vec<Vec<usize>>,
    #[case] expected_in: Vec<Vec<usize>>,
) -> Result<(), Failure> {
    let mut graph = StableDiGraph::<(), ()>::new();
    let nodes: Vec<NodeIndex> = iter::repeat_with(|| graph.add_node(())).take(count).collect();
    graph.extend_with_edges(edges.iter().map(|&(source, target)| (nodes[source], nodes[target])));
    let network = evaluation(graph)?;
    let unpack = |found: Vec<nonempty_collections::NEVec<NodeIndex>>| {
        found
            .into_iter()
            .map(|layer| {
                let mut indices = layer.into_iter().map(NodeIndex::index).collect::<Vec<_>>();
                indices.sort_unstable();
                indices
            })
            .collect::<Vec<_>>()
    };
    assert_eq!(unpack(layers(&network, Direction::Outgoing)), expected_out, "outgoing layers");
    assert_eq!(unpack(layers(&network, Direction::Incoming)), expected_in, "incoming layers");
    Ok(())
}

#[test]
fn layers_handle_deleted_node_holes_in_stable_graph() -> Result<(), Failure> {
    let mut graph = StableDiGraph::<(), ()>::new();
    let [first, dropped, second, last] = [(); 4].map(|()| graph.add_node(()));
    graph.extend_with_edges([(first, second), (second, last)]);
    graph.remove_node(dropped);
    let network = evaluation(graph)?;
    assert_eq!(layers(&network, Direction::Outgoing), vec![nev![first], nev![second], nev![last]], "hole-indexed graph layers cleanly");
    Ok(())
}

#[property_test]
fn topological_orders_every_edge_and_breaks_ties_by_key(
    #[strategy = (1_usize..9).prop_flat_map(|count| (
        proptest::collection::vec(0_u32..50, count),
        proptest::collection::vec(proptest::bool::weighted(0.3), count * (count - 1) / 2),
    ))]
    (keys, edge_flags): (Vec<u32>, Vec<bool>),
) {
    let mut graph = StableDiGraph::<u32, ()>::new();
    let nodes: Vec<NodeIndex> = keys.iter().map(|&key| graph.add_node(key)).collect();
    let pairs = (0..keys.len()).flat_map(|source| (source + 1..keys.len()).map(move |target| (source, target)));
    for ((source, target), linked) in iter::zip(pairs, edge_flags) {
        if linked {
            graph.add_edge(nodes[source], nodes[target], ());
        }
    }
    let network = evaluation(graph)?;
    for direction in [Direction::Outgoing, Direction::Incoming] {
        let ordered = topological(&network, |node| (network[node], node.index()), direction).map_err(|err| proptest::test_runner::TestCaseError::fail(format!("{err:?}")))?;
        let mut remaining = nodes.iter().copied().collect::<BTreeSet<_>>();
        for node in ordered {
            let expected = remaining
                .iter()
                .copied()
                .filter(|&candidate| network.neighbors_directed(candidate, direction.opposite()).all(|prior| !remaining.contains(&prior)))
                .min_by_key(|candidate| (network[*candidate], candidate.index()));
            proptest::prop_assert_eq!(Some(node), expected, "next vertex is the least key among ready vertices in {:?}", direction);
            remaining.remove(&node);
        }
        proptest::prop_assert!(remaining.is_empty(), "every vertex occurs in the ordering");
    }
}

#[property_test]
fn redundant_edges_preserve_reachability_and_reduce_idempotently(
    #[strategy = (1_usize..9).prop_flat_map(|count| (
        proptest::collection::vec(0_u8..3, count * (count - 1) / 2),
        proptest::collection::vec(proptest::bool::weighted(0.2), count),
    ))]
    (multiplicities, drop_flags): (Vec<u8>, Vec<bool>),
) {
    let count = drop_flags.len();
    let mut graph = StableDiGraph::<(), ()>::new();
    let nodes: Vec<NodeIndex> = iter::repeat_with(|| graph.add_node(())).take(count).collect();
    let pairs = (0..count).flat_map(|source| (source + 1..count).map(move |target| (source, target)));
    for ((source, target), copies) in iter::zip(pairs, multiplicities) {
        for _ in 0..copies {
            graph.add_edge(nodes[source], nodes[target], ());
        }
    }
    for (node, remove_node) in iter::zip(nodes, drop_flags) {
        if remove_node {
            graph.remove_node(node);
        }
    }
    let before = reachability(&graph);
    let network = evaluation(graph.clone())?;
    let extra = redundant(&network);
    for edge in extra {
        graph.remove_edge(edge);
    }
    let after = reachability(&graph);
    proptest::prop_assert_eq!(&after, &before, "removing redundant edges preserves exact transitive reachability");
    for edge in graph.edge_indices() {
        let mut without_edge = graph.clone();
        without_edge.remove_edge(edge);
        proptest::prop_assert_ne!(&reachability(&without_edge), &before, "retained edge {:?} is necessary", edge);
    }
    let reduced = evaluation(graph)?;
    proptest::prop_assert!(redundant(&reduced).is_empty(), "transitive reduction is idempotent");
}
