use core::iter;
use std::collections::BTreeSet;

use itertools::Itertools as _;
use nonempty_collections::nev;
use petgraph::Direction;
use petgraph::data::{Element, FromElements as _};
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use proptest::property_test;
use proptest::test_runner::TestCaseError;
use rasm_dependency_graph::{evaluation, layers, redundant, topological};
use rstest::rstest;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn reachability(graph: &StableDiGraph<(), ()>) -> BTreeSet<(NodeIndex, NodeIndex)> {
    graph
        .node_indices()
        .flat_map(|start| {
            gen move {
                let mut seen = graph.neighbors_directed(start, Direction::Outgoing).collect::<BTreeSet<_>>();
                let mut stack = seen.iter().copied().collect::<Vec<_>>();
                while let Some(next) = stack.pop() {
                    yield (start, next);
                    stack.extend(graph.neighbors_directed(next, Direction::Outgoing).filter(|&after| seen.insert(after)));
                }
            }
        })
        .collect()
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
    let graph = StableDiGraph::<(), ()>::from_elements(iter::repeat_n(Element::Node { weight: () }, count).chain(edges.iter().map(|&(source, target)| Element::Edge { source, target, weight: () })));
    let network = evaluation(graph)?;
    let unpack = |found: Vec<nonempty_collections::NEVec<NodeIndex>>| found.into_iter().map(|layer| layer.into_iter().map(NodeIndex::index).sorted_unstable().collect::<Vec<_>>()).collect::<Vec<_>>();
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
    let pairs = (0..keys.len()).flat_map(|source| (source + 1..keys.len()).map(move |target| (source, target)));
    let graph = StableDiGraph::<u32, ()>::from_elements(
        keys.iter()
            .map(|&weight| Element::Node { weight })
            .chain(iter::zip(pairs, edge_flags).filter(|&(_, linked)| linked).map(|((source, target), _)| Element::Edge { source, target, weight: () })),
    );
    let network = evaluation(graph)?;
    [Direction::Outgoing, Direction::Incoming].into_iter().try_for_each(|direction| {
        let ordered = topological(&network, |node| (network[node], node.index()), direction).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
        let remaining = ordered.into_iter().try_fold((0..keys.len()).map(NodeIndex::new).collect::<BTreeSet<_>>(), |remaining, node| {
            let expected = remaining
                .iter()
                .copied()
                .filter(|&candidate| network.neighbors_directed(candidate, direction.opposite()).all(|prior| !remaining.contains(&prior)))
                .min_by_key(|candidate| (network[*candidate], candidate.index()));
            proptest::prop_assert_eq!(Some(node), expected, "next vertex is the least key among ready vertices in {:?}", direction);
            Ok(remaining.into_iter().filter(|&held| held != node).collect::<BTreeSet<_>>())
        })?;
        proptest::prop_assert!(remaining.is_empty(), "every vertex occurs in the ordering");
        Ok(())
    })?;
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
    let pairs = (0..count).flat_map(|source| (source + 1..count).map(move |target| (source, target)));
    let graph = StableDiGraph::<(), ()>::from_elements(
        iter::repeat_n(Element::Node { weight: () }, count).chain(
            iter::zip(pairs, multiplicities).flat_map(|((source, target), copies)| iter::repeat_n(Element::Edge { source, target, weight: () }, usize::from(copies))),
        ),
    )
    .filter_map(|node, &()| (!drop_flags[node.index()]).then_some(()), |_, &()| Some(()));
    let before = reachability(&graph);
    let network = evaluation(graph.clone())?;
    let extra = redundant(&network);
    let reduced = graph.filter_map(|_, &()| Some(()), |edge, &()| (!extra.contains(&edge)).then_some(()));
    let after = reachability(&reduced);
    proptest::prop_assert_eq!(&after, &before, "removing redundant edges preserves exact transitive reachability");
    reduced.edge_indices().try_for_each(|edge| {
        let without_edge = reduced.filter_map(|_, &()| Some(()), |other, &()| (other != edge).then_some(()));
        proptest::prop_assert_ne!(&reachability(&without_edge), &before, "retained edge {:?} is necessary", edge);
        Ok(())
    })?;
    let reduced = evaluation(reduced)?;
    proptest::prop_assert!(redundant(&reduced).is_empty(), "transitive reduction is idempotent");
}
