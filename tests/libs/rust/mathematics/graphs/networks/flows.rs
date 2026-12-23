use core::{assert_matches, iter};
use std::collections::BTreeSet;

use approx::assert_relative_eq;
use petgraph::graph::{EdgeIndex, NodeIndex};
use petgraph::stable_graph::StableUnGraph;
use petgraph::visit::EdgeRef as _;
use petgraph::{Directed, EdgeType, Undirected};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_graphs::networks::flows::{Cardinality, matching, maximum};
use rasm_graphs::networks::{NetworkError, Refusal};
use rstest::rstest;
use typed_floats::tf64::PositiveFinite;

use super::{graph, positive_graph};
use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn check_flow<Ty>(edges: &[(usize, usize, u16)], supply: usize, demand: usize) -> Result<(), TestCaseError>
where Ty: EdgeType {
    let network = graph::<_, Ty>(5, edges.iter().copied());
    let contains = |side: usize, node: NodeIndex| side & (1 << node.index()) != 0;
    let crossing = |side| {
        network.edge_references().filter(move |edge| match (contains(side, edge.source()), contains(side, edge.target())) {
            (true, false) => true,
            (false, true) => !Ty::is_directed(),
            _ => false,
        })
    };
    let capacity = |side| crossing(side).map(|edge| u32::from(*edge.weight())).sum::<u32>();
    let sources = network.node_indices().filter(|&node| contains(supply, node));
    let sinks = network.node_indices().filter(|&node| contains(demand, node));
    let result = maximum(&network, sources, sinks, |edge| PositiveFinite::from(*edge.weight()))?;

    let expected = (0..(1 << network.node_count())).filter(|side| side & supply == supply && side & demand == 0).map(capacity).min().ok_or_else(|| TestCaseError::fail("missing feasible cut"))?;
    let returned_mask = result.cut.side.iter().map(|node| 1 << node.index()).sum::<usize>();
    let expected_edges = crossing(returned_mask).map(|edge| edge.id()).collect::<BTreeSet<_>>();
    prop_assert_eq!(returned_mask & supply, supply);
    prop_assert_eq!(returned_mask & demand, 0);
    prop_assert_eq!(&result.cut.edges, &expected_edges);
    prop_assert_eq!(result.cut.value.to_bits(), f64::from(expected).to_bits());
    prop_assert_eq!(f64::from(capacity(returned_mask)).to_bits(), f64::from(expected).to_bits());

    let mut balances = vec![0.0; network.node_count()];
    network.edge_references().try_for_each(|edge| {
        let (left, right, limit) = (edge.source().index(), edge.target().index(), *edge.weight());
        let flow = result.flows.get(&edge.id()).copied().unwrap_or_default();
        prop_assert!((!Ty::is_directed() || flow >= 0.0) && flow.abs() <= f64::from(limit), "arc {}->{} capacity {} flow {}", left, right, limit, flow);
        balances[left] += flow;
        balances[right] -= flow;
        Ok(())
    })?;
    let (supplied, demanded) = balances.into_iter().enumerate().try_fold((0.0, 0.0), |(supplied, demanded), (index, balance)| {
        let node = NodeIndex::new(index);
        match (contains(supply, node), contains(demand, node)) {
            (true, _) => Ok((supplied + balance, demanded)),
            (_, true) => Ok((supplied, demanded + balance)),
            (false, false) => {
                prop_assert_eq!(balance.abs().to_bits(), 0.0_f64.to_bits(), "interior node {}", index);
                Ok((supplied, demanded))
            }
        }
    })?;
    prop_assert_eq!((supplied - f64::from(expected)).abs().to_bits(), 0.0_f64.to_bits());
    prop_assert_eq!((demanded + f64::from(expected)).abs().to_bits(), 0.0_f64.to_bits());
    Ok(())
}

fn matching_score(edges: &[(usize, usize, i16)], chosen: usize) -> Option<(u32, i128)> {
    edges
        .iter()
        .enumerate()
        .filter(|&(index, _)| chosen & (1 << index) != 0)
        .try_fold((0_usize, 0_i128), |(used, total), (_, &(left, right, weight))| {
            let endpoints = (1 << left) | (1 << right);
            (left != right && used & endpoints == 0).then_some((used | endpoints, total + i128::from(weight)))
        })
        .map(|(_, total)| (chosen.count_ones(), total))
}

// --- [FIXTURES] ------------------------------------------------------------------------

const FRACTIONAL_CAPACITY: f64 = 0.1 + 0.2;

// --- [TESTS] ---------------------------------------------------------------------------

// --- [MAXIMUM_FLOW]

#[property_test]
fn directed_multigraph_maximum_matches_every_terminal_cut(#[strategy = proptest::collection::vec((0_usize..5, 0_usize..5, 0_u16..11), 0..18)] edges: Vec<(usize, usize, u16)>) {
    check_flow::<Directed>(&edges, 0b00011, 0b10000)?;
}

#[property_test]
fn undirected_multigraph_maximum_matches_every_terminal_cut(#[strategy = proptest::collection::vec((0_usize..5, 0_usize..5, 0_u16..11), 0..18)] edges: Vec<(usize, usize, u16)>) {
    check_flow::<Undirected>(&edges, 0b00001, 0b11000)?;
}

#[test]
fn fractional_parallel_supply_has_cut_capacity_equal_to_flow() -> Result<(), Failure> {
    let network = positive_graph::<Directed>(3, [(0, 1, 0.1), (0, 1, 0.2), (1, 2, 0.1 + 0.2)])?;
    let result = maximum(&network, [NodeIndex::new(0)], [NodeIndex::new(2)], |edge| *edge.weight())?;
    assert_relative_eq!(result.cut.value, 0.3, epsilon = 1.0e-15);
    assert_relative_eq!(result.cut.edges.iter().map(|&edge| network[edge].get()).sum::<f64>(), 0.3, epsilon = 1.0e-15);
    assert!(!result.cut.side.contains(&NodeIndex::new(2)), "sink is not in the residual source component");
    Ok(())
}

#[test]
fn maximum_reports_coincident_and_missing_nodes() {
    let network = graph::<_, Directed>(2, [(0, 1, 1_u16)]);
    let result = maximum(&network, [NodeIndex::new(0), NodeIndex::new(2)], [NodeIndex::new(0), NodeIndex::new(3)], |edge| PositiveFinite::from(*edge.weight()));
    let expected = vec![Refusal::Missing(NodeIndex::new(2)), Refusal::Missing(NodeIndex::new(3)), Refusal::Coincident(NodeIndex::new(0))];
    assert_matches!(result, Err(NetworkError::Refused(refusals)) if refusals.iter().copied().collect::<Vec<_>>() == expected);
}

#[rstest]
#[case::no_supply(&[], &[2], &[])]
#[case::no_demand(&[0], &[], &[0, 1, 2])]
fn maximum_without_both_terminal_sets_has_no_flow(#[case] sources: &[usize], #[case] sinks: &[usize], #[case] expected_side: &[usize]) -> Result<(), Failure> {
    let network = positive_graph::<Directed>(3, [(0, 1, 2.0), (1, 2, 5.0)])?;
    let result = maximum(&network, sources.iter().copied().map(NodeIndex::new), sinks.iter().copied().map(NodeIndex::new), |edge| *edge.weight())?;
    assert_relative_eq!(result.cut.value, 0.0);
    assert_eq!(result.flows, std::collections::BTreeMap::new());
    assert_eq!(result.cut.edges, BTreeSet::new());
    assert_eq!(result.cut.side, expected_side.iter().copied().map(NodeIndex::new).collect());
    Ok(())
}

#[rstest]
#[case::roundoff_cannot_open_a_saturated_cut(vec![(0, 1, 1.7), (1, 2, 0.4), (1, 2, 0.7), (1, 2, 0.5), (1, 2, 0.1)], &[0], 0, 1.7)]
#[case::unsaturated_tiny_arc(vec![(0, 1, 1.0e-300), (0, 2, 0.3)], &[0, 1], 1, 0.3)]
#[case::unsaturated_one_ulp(vec![(0, 1, FRACTIONAL_CAPACITY), (1, 2, FRACTIONAL_CAPACITY.next_down())], &[0, 1], 1, FRACTIONAL_CAPACITY.next_down())]
#[case::saturated_by_small_augmentations({
    let large = FRACTIONAL_CAPACITY.next_down();
    let small = (FRACTIONAL_CAPACITY - large) / 4.0;
    iter::chain([(0, 1, FRACTIONAL_CAPACITY), (1, 2, large)], (3..8).flat_map(|node| [(1, node, small), (node, 2, small)])).collect()
}, &[0], 0, FRACTIONAL_CAPACITY)]
fn residual_reachability_distinguishes_tiny_capacity_from_roundoff(
    #[case] edges: Vec<(usize, usize, f64)>,
    #[case] side: &[usize],
    #[case] crossing: usize,
    #[case] value: f64,
) -> Result<(), Failure> {
    let count = edges.iter().flat_map(|&(source, target, _)| [source, target]).max().map_or(0, |index| index + 1);
    let network = positive_graph::<Directed>(count, edges)?;
    let result = maximum(&network, [NodeIndex::new(0)], [NodeIndex::new(2)], |edge| *edge.weight())?;
    assert_eq!(result.cut.value.to_bits(), value.to_bits());
    assert_eq!(result.cut.side, side.iter().copied().map(NodeIndex::new).collect());
    assert_eq!(result.cut.edges, BTreeSet::from([EdgeIndex::new(crossing)]));
    Ok(())
}

// --- [MATCHING]

#[test]
fn matching_ignores_self_loops_and_dominated_parallel_weights_before_overflow() -> Result<(), Failure> {
    let network = graph::<_, Undirected>(2, [(0, 0, i128::MAX), (0, 1, 7), (0, 1, i128::MIN)]);
    assert_eq!(matching(&network, |edge| *edge.weight(), Cardinality::Maximum)?, BTreeSet::from([EdgeIndex::new(1)]));
    Ok(())
}

#[test]
fn matching_maps_compacted_solver_indices_back_to_sparse_nodes() -> Result<(), Failure> {
    let mut network: StableUnGraph<(), i128> = crate::from_parts([(); 4], [(2, 3, 9), (0, 2, 2)]);
    network.remove_node(NodeIndex::new(1));
    assert_eq!(matching(&network, |edge| *edge.weight(), Cardinality::Any)?, BTreeSet::from([EdgeIndex::new(0)]));
    Ok(())
}

#[test]
fn matching_refuses_relevant_overflow() {
    let network = graph::<_, Undirected>(2, [(0, 1, i128::MAX)]);
    assert_matches!(matching(&network, |edge| *edge.weight(), Cardinality::Maximum), Err(NetworkError::Overflow));
}

#[property_test]
fn weight_matching_matches_exhaustive_feasible_subsets(#[strategy = proptest::collection::vec((0_usize..6, 0_usize..6, -10_i16..11), 0..10)] edges: Vec<(usize, usize, i16)>) {
    let network = graph::<_, Undirected>(6, edges.iter().copied());
    let (best, largest) = (0..(1 << edges.len())).filter_map(|chosen| matching_score(&edges, chosen)).fold((0, (0, 0)), |(best, largest), score| (best.max(score.1), largest.max(score)));
    let any = matching(&network, |edge| i128::from(*edge.weight()), Cardinality::Any)?;
    let maximum_cardinality = matching(&network, |edge| i128::from(*edge.weight()), Cardinality::Maximum)?;
    let read_score = |chosen: BTreeSet<EdgeIndex>| matching_score(&edges, chosen.into_iter().map(|edge| 1 << edge.index()).sum());
    prop_assert_eq!(read_score(any).map(|(_, weight)| weight), Some(best));
    prop_assert_eq!(read_score(maximum_cardinality), Some(largest));
}
