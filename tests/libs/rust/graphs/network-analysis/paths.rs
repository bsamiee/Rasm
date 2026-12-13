use core::iter;
use std::collections::{BTreeMap, BTreeSet};

use petgraph::Directed;
use petgraph::graph::{EdgeIndex, NodeIndex};
use petgraph::visit::{EdgeRef, IntoEdgeReferences as _};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert_eq, property_test};
use rasm_network_analysis::{Catchment, catchment};
use typed_floats::as_const;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use crate::{Failure, Missing, graph, positive_graph};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn radius_rejects_cheaper_queued_path_without_losing_feasible_successors() -> Result<(), Failure> {
    let network = graph::<_, Directed>(5, &[(0, 1, (5_u16, 1_u16)), (0, 2, (1, 1)), (2, 1, (1, 2)), (1, 3, (1, 1)), (3, 4, (1, 1))]);
    let got = catchment(
        &network,
        NodeIndex::new(0),
        |edge| PositiveFinite::from(edge.weight().0),
        |edge, _| PositiveFinite::from(edge.weight().1),
        Catchment { radius: Some(PositiveFinite::from(2_u16)), .. },
    )?;
    assert_eq!(got.keys().map(|node| node.index()).collect::<BTreeSet<_>>(), BTreeSet::from([0, 1, 2, 3]));
    assert_eq!(got[&NodeIndex::new(3)].distance.to_bits(), 6.0_f64.to_bits());
    assert_eq!(got[&NodeIndex::new(3)].extent.to_bits(), 2.0_f64.to_bits());
    Ok(())
}

#[rstest::rstest]
#[case::exact_shortest(None, 1.0, &[2])]
#[case::just_below_relative_limit(Some(0.049), 1.0, &[2])]
#[case::at_relative_limit(Some(0.05), 2.0, &[2, 3])]
fn tolerance_retains_eligible_paths_without_changing_minimum_cost(#[case] tolerance: Option<f64>, #[case] paths: f64, #[case] predecessors: &[usize]) -> Result<(), Failure> {
    let network = positive_graph::<Directed>(4, &[(0, 1, 4.0), (0, 2, 4.0), (1, 3, 6.0), (2, 3, 6.5)])?;
    let reached = catchment(&network, NodeIndex::new(0), |edge| *edge.weight(), |_, cost| cost, Catchment { tolerance: tolerance.map(StrictlyPositiveFinite::new).transpose()?, .. })?;
    let target = &reached[&NodeIndex::new(3)];
    approx::assert_relative_eq!(target.distance, 10.0);
    approx::assert_relative_eq!(target.extent, 10.0);
    approx::assert_relative_eq!(target.paths, paths);
    assert_eq!(target.predecessors.iter().map(|edge| edge.id().index()).collect::<BTreeSet<_>>(), predecessors.iter().copied().collect());
    Ok(())
}

#[rstest::rstest]
#[case::unbounded(None, 2.0)]
#[case::room_for_both(Some(11.5), 2.0)]
#[case::one_prefix_runs_out_of_room(Some(11.0), 1.0)]
fn tolerated_prefixes_keep_their_extent_through_the_next_leg(#[case] radius: Option<f64>, #[case] paths: f64) -> Result<(), Failure> {
    let network = positive_graph::<Directed>(5, &[(0, 1, 4.0), (0, 2, 4.0), (1, 3, 6.0), (2, 3, 6.5), (3, 4, 1.0)])?;
    let reached = catchment(
        &network,
        NodeIndex::new(0),
        |edge| *edge.weight(),
        |_, cost| cost,
        Catchment { radius: radius.map(PositiveFinite::new).transpose()?, tolerance: Some(as_const!(StrictlyPositiveFinite, 0.05)), .. },
    )?;
    approx::assert_relative_eq!(reached[&NodeIndex::new(3)].paths, 2.0);
    let target = &reached[&NodeIndex::new(4)];
    approx::assert_relative_eq!(target.distance, 11.0);
    approx::assert_relative_eq!(target.extent, 11.0);
    approx::assert_relative_eq!(target.paths, paths);
    assert_eq!(target.predecessors.iter().map(EdgeRef::id).collect::<Vec<_>>(), vec![EdgeIndex::new(4)]);
    Ok(())
}

#[test]
fn catchment_incoming_reverses_the_search_but_retains_original_edges() -> Result<(), Failure> {
    let network = positive_graph::<Directed>(3, &[(0, 1, 2.0), (1, 2, 3.0)])?;
    let reached = catchment(&network, NodeIndex::new(2), |edge| *edge.weight(), |_, cost| cost, Catchment { direction: petgraph::Direction::Incoming, .. })?;
    approx::assert_relative_eq!(reached[&NodeIndex::new(0)].distance, 5.0);
    assert_eq!(
        reached[&NodeIndex::new(0)].predecessors.iter().map(|edge| (edge.source(), edge.target(), edge.id())).collect::<Vec<_>>(),
        vec![(NodeIndex::new(0), NodeIndex::new(1), EdgeIndex::new(0))]
    );
    Ok(())
}

#[test]
fn route_chooses_the_cheapest_parallel_leg_and_returns_no_reverse_route() -> Result<(), Failure> {
    let network = positive_graph::<Directed>(3, &[(0, 1, 9.0), (0, 1, 2.0), (1, 2, 3.0), (0, 2, 8.0)])?;
    let route = rasm_network_analysis::route(&network, NodeIndex::new(0), |node| node == NodeIndex::new(2), |edge| *edge.weight(), |_| typed_floats::tf64::ZERO)?
        .ok_or(Failure::Missing(Missing::ForwardRoute))?;
    approx::assert_relative_eq!(route.distance, 5.0);
    assert_eq!(route.steps.iter().map(EdgeRef::id).collect::<Vec<_>>(), vec![EdgeIndex::new(1), EdgeIndex::new(2)]);
    assert_eq!(rasm_network_analysis::route(&network, NodeIndex::new(2), |node| node == NodeIndex::new(0), |edge| *edge.weight(), |_| typed_floats::tf64::ZERO)?, None);
    Ok(())
}

#[rstest::rstest]
#[case::straight(0.0, 0.0)]
#[case::quarter_turn(45.0, 0.5)]
#[case::right_angle(90.0, 1.0)]
#[case::obtuse(135.0, 1.5)]
#[case::reversal(180.0, 2.0)]
fn segment_turns_measure_angle_in_right_angle_units(#[case] degrees: f64, #[case] expected: f64) -> Result<(), Failure> {
    let network = graph::<_, Directed>(3, &[(0, 1, 0.0), (1, 2, degrees.to_radians())]);
    let segments = rasm_network_analysis::segments(&network, |edge| {
        let (sine, cosine) = edge.weight().sin_cos();
        [nalgebra::Unit::new_normalize(nalgebra::Vector2::new(cosine, sine)); 2]
    })?;
    assert_eq!(segments.node_weights().copied().collect::<BTreeSet<_>>(), BTreeSet::from([EdgeIndex::new(0), EdgeIndex::new(1)]));
    assert_eq!(segments.edge_count(), 1);
    let edge = segments.edge_references().next().ok_or(Failure::Missing(Missing::SegmentTurn))?;
    assert_eq!((segments[edge.source()], segments[edge.target()]), (EdgeIndex::new(0), EdgeIndex::new(1)));
    approx::assert_abs_diff_eq!(edge.weight().get(), expected, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn radius_pruning_uses_discovered_nodes_extent_even_when_distance_overflows() -> Result<(), Failure> {
    let largest_cost = as_const!(PositiveFinite, f64::MAX);
    let unit = PositiveFinite::from(1_u16);
    let network = graph::<_, Directed>(4, &[(0, 1, (largest_cost, unit)), (1, 2, (largest_cost, unit)), (2, 3, (unit, unit))]);
    let reached = catchment(
        &network,
        NodeIndex::new(0),
        |edge| edge.weight().0,
        |edge, _| edge.weight().1,
        Catchment { radius: Some(PositiveFinite::from(2_u16)), tolerance: Some(as_const!(StrictlyPositiveFinite, 0.1)), .. },
    )?;
    assert_eq!(reached.keys().map(|node| node.index()).collect::<BTreeSet<_>>(), BTreeSet::from([0, 1, 2]));
    let overflowed = &reached[&NodeIndex::new(2)];
    assert_eq!(overflowed.distance.to_bits(), f64::INFINITY.to_bits());
    approx::assert_relative_eq!(overflowed.extent, 2.0);
    approx::assert_relative_eq!(overflowed.paths, 1.0);
    Ok(())
}

#[property_test]
fn radius_and_path_multiplicity_match_enumerated_bounded_simple_walks(
    #[strategy = proptest::collection::vec((0_usize..5, 0_usize..5, (1_u16..6, 0_u16..6)), 0..13)] edges: Vec<(usize, usize, (u16, u16))>,
    #[strategy = 0_u16..13] radius: u16,
) {
    let network = graph::<_, Directed>(5, &edges);
    let reached = catchment(
        &network,
        NodeIndex::new(0),
        |edge| PositiveFinite::from(edge.weight().0),
        |edge, _| PositiveFinite::from(edge.weight().1),
        Catchment { radius: Some(PositiveFinite::from(radius)), .. },
    )?;
    let walks = iter::successors(Some(vec![(0_usize, 0_u32, 0_u32, 1_usize, None)]), |previous| {
        Some(
            previous
                .iter()
                .flat_map(|&(at, spent, covered, seen, _)| {
                    edges.iter().enumerate().filter_map(move |(index, &(from, to, (step, span)))| {
                        let cost = spent + u32::from(step);
                        let extent = covered + u32::from(span);
                        (from == at && seen & (1 << to) == 0 && extent <= u32::from(radius)).then_some((to, cost, extent, seen | (1 << to), Some(index)))
                    })
                })
                .collect(),
        )
    })
    .take(5)
    .flatten()
    .collect::<Vec<_>>();
    let wanted = (0..5)
        .filter_map(|node| {
            let cost = walks.iter().filter(|&&(target, ..)| target == node).map(|&(_, spent, ..)| spent).min()?;
            let shortest = walks.iter().filter(|&&(target, spent, ..)| target == node && spent == cost).collect::<Vec<_>>();
            let extent = shortest.iter().map(|&&(_, _, extent, ..)| extent).min()?;
            Some(
                u32::try_from(shortest.len())
                    .map(|count| (node, (f64::from(cost), f64::from(extent), f64::from(count), shortest.iter().filter_map(|&&(_, _, _, _, last)| last).collect::<BTreeSet<_>>()))),
            )
        })
        .try_collect::<BTreeMap<_, _>>()?;
    prop_assert_eq!(reached.keys().map(|node| node.index()).collect::<BTreeSet<_>>(), wanted.keys().copied().collect::<BTreeSet<_>>());
    wanted.into_iter().try_for_each(|(node, (cost, extent, count, predecessors))| {
        let found = reached.get(&NodeIndex::new(node)).ok_or_else(|| TestCaseError::fail("bounded path missing"))?;
        prop_assert_eq!((found.distance.to_bits(), found.extent.to_bits(), found.paths.to_bits()), (cost.to_bits(), extent.to_bits(), count.to_bits()));
        prop_assert_eq!(found.predecessors.iter().map(|edge| edge.id().index()).collect::<BTreeSet<_>>(), predecessors);
        Ok(())
    })?;
}
