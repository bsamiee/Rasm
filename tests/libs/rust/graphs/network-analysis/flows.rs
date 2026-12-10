use core::assert_matches;
use std::collections::BTreeSet;

use approx::assert_relative_eq;
use petgraph::graph::{EdgeIndex, NodeIndex};
use petgraph::stable_graph::StableUnGraph;
use petgraph::{Directed, EdgeType, Undirected};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test as proptest};
use rasm_network_analysis::{Cardinality, NetworkError, Refusal, matching, maximum};
use rstest::rstest;
use typed_floats::tf64::PositiveFinite;

use crate::{Failure, graph, positive_graph};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn roundoff_does_not_open_a_saturated_source_cut() -> Result<(), Failure> {
    let network = positive_graph::<Directed>(3, &[(0, 1, 1.7), (1, 2, 0.4), (1, 2, 0.7), (1, 2, 0.5), (1, 2, 0.1)])?;
    let result = maximum(&network, [NodeIndex::new(0)], [NodeIndex::new(2)], |edge| *edge.weight())?;
    assert_relative_eq!(result.cut.value, 1.7, epsilon = 1.0e-15);
    assert_eq!(result.cut.side, BTreeSet::from([NodeIndex::new(0)]));
    assert_eq!(result.cut.edges, BTreeSet::from([EdgeIndex::new(0)]));
    Ok(())
}

#[test]
fn fractional_parallel_supply_has_cut_capacity_equal_to_flow() -> Result<(), Failure> {
    let network = positive_graph::<Directed>(3, &[(0, 1, 0.1), (0, 1, 0.2), (1, 2, 0.1 + 0.2)])?;
    let result = maximum(&network, [NodeIndex::new(0)], [NodeIndex::new(2)], |edge| *edge.weight())?;
    assert_relative_eq!(result.cut.value, 0.3, epsilon = 1.0e-15);
    assert_relative_eq!(result.cut.edges.iter().map(|&edge| network[edge].get()).sum::<f64>(), 0.3, epsilon = 1.0e-15);
    assert!(!result.cut.side.contains(&NodeIndex::new(2)), "sink is not in the residual source component");
    Ok(())
}

#[rstest]
#[case::no_supply(&[], &[2], &[])]
#[case::no_demand(&[0], &[], &[0, 1, 2])]
fn maximum_without_both_terminal_sets_has_no_flow(#[case] sources: &[usize], #[case] sinks: &[usize], #[case] expected_side: &[usize]) -> Result<(), Failure> {
    let network = positive_graph::<Directed>(3, &[(0, 1, 2.0), (1, 2, 5.0)])?;
    let result = maximum(&network, sources.iter().copied().map(NodeIndex::new), sinks.iter().copied().map(NodeIndex::new), |edge| *edge.weight())?;
    assert_relative_eq!(result.cut.value, 0.0);
    assert_eq!(result.flows, std::collections::BTreeMap::new());
    assert_eq!(result.cut.edges, BTreeSet::new());
    assert_eq!(result.cut.side, expected_side.iter().copied().map(NodeIndex::new).collect());
    Ok(())
}

#[test]
fn maximum_reports_coincident_and_missing_nodes() {
    let network = graph::<_, Directed>(2, &[(0, 1, 1_u16)]);
    let result = maximum(&network, [NodeIndex::new(0), NodeIndex::new(2)], [NodeIndex::new(0), NodeIndex::new(3)], |edge| PositiveFinite::from(*edge.weight()));
    let expected = vec![Refusal::Missing(NodeIndex::new(2)), Refusal::Missing(NodeIndex::new(3)), Refusal::Coincident(NodeIndex::new(0))];
    assert_matches!(result, Err(NetworkError::Refused(refusals)) if refusals.iter().copied().collect::<Vec<_>>() == expected);
}

fn capacity<Ty>(edges: &[(usize, usize, u16)], side: usize) -> u32
where Ty: EdgeType {
    let contains = |node| side & (1_usize << node) != 0;
    edges.iter().filter(|&&(left, right, _)| (contains(left) && !contains(right)) || (!Ty::is_directed() && contains(right) && !contains(left))).map(|&(_, _, weight)| u32::from(weight)).sum()
}

fn check_flow<Ty>(edges: &[(usize, usize, u16)], supply: usize, demand: usize) -> Result<(), TestCaseError>
where Ty: EdgeType {
    let network = graph::<_, Ty>(5, edges);
    let sources = (0..5).filter(|node| supply & (1 << node) != 0).map(NodeIndex::new);
    let sinks = (0..5).filter(|node| demand & (1 << node) != 0).map(NodeIndex::new);
    let result = maximum(&network, sources, sinks, |edge| PositiveFinite::from(*edge.weight()))?;
    let expected = (0..32).filter(|side| side & supply == supply && side & demand == 0).map(|side| capacity::<Ty>(edges, side)).min().ok_or_else(|| TestCaseError::fail("missing feasible cut"))?;
    let belongs = |node| result.cut.side.contains(&NodeIndex::new(node));
    let returned_mask = result.cut.side.iter().map(|node| 1 << node.index()).sum::<usize>();
    let expected_edges = edges
        .iter()
        .enumerate()
        .filter(|&(_, &(left, right, _))| (belongs(left) && !belongs(right)) || (!Ty::is_directed() && belongs(right) && !belongs(left)))
        .map(|(index, _)| EdgeIndex::new(index))
        .collect::<BTreeSet<_>>();
    prop_assert_eq!(returned_mask & supply, supply);
    prop_assert_eq!(returned_mask & demand, 0);
    prop_assert_eq!(&result.cut.edges, &expected_edges);
    prop_assert_eq!(result.cut.value.to_bits(), f64::from(expected).to_bits());
    prop_assert_eq!(f64::from(capacity::<Ty>(edges, returned_mask)).to_bits(), f64::from(expected).to_bits());
    let balances = (0..5)
        .map(|node| {
            edges
                .iter()
                .enumerate()
                .map(|(index, &(left, right, _))| {
                    let flow = result.flows.get(&EdgeIndex::new(index)).copied().unwrap_or_default();
                    match (left == node, right == node) {
                        (true, false) => flow,
                        (false, true) => -flow,
                        _ => 0.0,
                    }
                })
                .sum::<f64>()
        })
        .collect::<Vec<_>>();
    for (&(left, right, capacity), index) in edges.iter().zip(0..) {
        let flow = result.flows.get(&EdgeIndex::new(index)).copied().unwrap_or_default();
        prop_assert!((!Ty::is_directed() || flow >= 0.0) && flow.abs() <= f64::from(capacity), "arc {}->{} capacity {} flow {}", left, right, capacity, flow);
    }
    for (node, &balance) in balances.iter().enumerate().filter(|&(node, _)| (supply | demand) & (1 << node) == 0) {
        prop_assert_eq!(balance.abs().to_bits(), 0.0_f64.to_bits(), "interior node {}", node);
    }
    let supplied = balances.iter().enumerate().filter(|&(node, _)| supply & (1 << node) != 0).map(|(_, balance)| balance).sum::<f64>();
    let demanded = balances.iter().enumerate().filter(|&(node, _)| demand & (1 << node) != 0).map(|(_, balance)| balance).sum::<f64>();
    prop_assert_eq!((supplied - f64::from(expected)).abs().to_bits(), 0.0_f64.to_bits());
    prop_assert_eq!((demanded + f64::from(expected)).abs().to_bits(), 0.0_f64.to_bits());
    Ok(())
}

#[proptest]
fn directed_multigraph_maximum_matches_every_terminal_cut(#[strategy = proptest::collection::vec((0_usize..5, 0_usize..5, 0_u16..11), 0..18)] edges: Vec<(usize, usize, u16)>) {
    check_flow::<Directed>(&edges, 0b00011, 0b10000)?;
}

#[proptest]
fn undirected_multigraph_maximum_matches_every_terminal_cut(#[strategy = proptest::collection::vec((0_usize..5, 0_usize..5, 0_u16..11), 0..18)] edges: Vec<(usize, usize, u16)>) {
    check_flow::<Undirected>(&edges, 0b00001, 0b11000)?;
}

fn matching_score(edges: &[(usize, usize, i16)], chosen: usize) -> Option<(usize, i128)> {
    let selected = edges.iter().enumerate().filter(|&(index, _)| chosen & (1 << index) != 0).map(|(_, &(left, right, weight))| (left, right, weight)).collect::<Vec<_>>();
    let endpoints = selected.iter().flat_map(|&(left, right, _)| [left, right]).collect::<BTreeSet<_>>();
    (endpoints.len() == selected.len() * 2).then(|| (selected.len(), selected.iter().map(|&(_, _, weight)| i128::from(weight)).sum()))
}

#[proptest]
fn weight_matching_matches_exhaustive_feasible_subsets(#[strategy = proptest::collection::vec((0_usize..6, 0_usize..6, -10_i16..11), 0..10)] edges: Vec<(usize, usize, i16)>) {
    let network = graph::<_, Undirected>(6, &edges);
    let scores = (0..(1 << edges.len())).filter_map(|chosen| matching_score(&edges, chosen)).collect::<Vec<_>>();
    let any = matching(&network, |edge| i128::from(*edge.weight()), Cardinality::Any)?;
    let maximum_cardinality = matching(&network, |edge| i128::from(*edge.weight()), Cardinality::Maximum)?;
    let read_score = |chosen: BTreeSet<EdgeIndex>| matching_score(&edges, chosen.into_iter().map(|edge| 1 << edge.index()).sum());
    prop_assert_eq!(read_score(any).map(|(_, weight)| weight), scores.iter().map(|&(_, weight)| weight).max());
    prop_assert_eq!(read_score(maximum_cardinality), scores.into_iter().max());
}

#[test]
fn matching_ignores_self_loops_and_dominated_parallel_weights_before_overflow() -> Result<(), Failure> {
    let network = graph::<_, Undirected>(2, &[(0, 0, i128::MAX), (0, 1, 7), (0, 1, i128::MIN)]);
    assert_eq!(matching(&network, |edge| *edge.weight(), Cardinality::Maximum)?, BTreeSet::from([EdgeIndex::new(1)]));
    Ok(())
}

#[test]
fn matching_refuses_relevant_overflow() {
    let network = graph::<_, Undirected>(2, &[(0, 1, i128::MAX)]);
    assert_matches!(matching(&network, |edge| *edge.weight(), Cardinality::Maximum), Err(NetworkError::Overflow));
}

#[test]
fn matching_maps_compacted_solver_indices_back_to_sparse_nodes() -> Result<(), Failure> {
    let mut network = StableUnGraph::<(), i128>::default();
    let [first, hole, second, third] = [(); 4].map(|()| network.add_node(()));
    network.remove_node(hole);
    let chosen = network.add_edge(second, third, 9);
    network.add_edge(first, second, 2);
    assert_eq!(matching(&network, |edge| *edge.weight(), Cardinality::Any)?, BTreeSet::from([chosen]));
    Ok(())
}

#[test]
fn residual_reachability_retains_unsaturated_tiny_capacities() -> Result<(), Failure> {
    let network = positive_graph::<Directed>(3, &[(0, 1, 1.0e-300), (0, 2, 0.3)])?;
    let result = maximum(&network, [NodeIndex::new(0)], [NodeIndex::new(2)], |edge| *edge.weight())?;
    assert_eq!(result.cut.side, BTreeSet::from([NodeIndex::new(0), NodeIndex::new(1)]));
    assert_eq!(result.cut.edges, BTreeSet::from([EdgeIndex::new(1)]));
    Ok(())
}

#[test]
fn saturated_fractional_arc_does_not_leak_when_small_augmentations_round_away() -> Result<(), Failure> {
    let capacity = 0.1_f64 + 0.2;
    let large = capacity.next_down();
    let small = (capacity - large) / 4.0;
    let edges = [(0, 1, capacity), (1, 2, large)].into_iter().chain((3..8).flat_map(|node| [(1, node, small), (node, 2, small)])).collect::<Vec<_>>();
    let network = positive_graph::<Directed>(8, &edges)?;
    let result = maximum(&network, [NodeIndex::new(0)], [NodeIndex::new(2)], |edge| *edge.weight())?;
    assert_eq!(result.cut.value.to_bits(), capacity.to_bits());
    assert_eq!(result.cut.side, BTreeSet::from([NodeIndex::new(0)]));
    assert_eq!(result.cut.edges, BTreeSet::from([EdgeIndex::new(0)]));
    Ok(())
}

#[test]
fn residual_reachability_keeps_one_ulp_of_real_unsaturated_capacity() -> Result<(), Failure> {
    let capacity = 0.1_f64 + 0.2;
    let downstream = capacity.next_down();
    let network = positive_graph::<Directed>(3, &[(0, 1, capacity), (1, 2, downstream)])?;
    let result = maximum(&network, [NodeIndex::new(0)], [NodeIndex::new(2)], |edge| *edge.weight())?;
    assert_eq!(result.cut.value.to_bits(), downstream.to_bits());
    assert_eq!(result.cut.side, BTreeSet::from([NodeIndex::new(0), NodeIndex::new(1)]));
    assert_eq!(result.cut.edges, BTreeSet::from([EdgeIndex::new(1)]));
    Ok(())
}
