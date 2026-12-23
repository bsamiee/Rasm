use core::iter;
use core::panic::Location;
use std::collections::BTreeSet;

use itertools::Itertools as _;
use petgraph::Directed;
use petgraph::graph::{EdgeIndex, NodeIndex};
use petgraph::visit::{EdgeRef, IntoEdgeReferences as _};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_graphs::networks::paths::{Catchment, Paths, route, segments};
use typed_floats::as_const;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use super::{graph, positive_graph};
use crate::Failure;

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CATCHMENT]

#[test]
fn catchment_incoming_reverses_the_search_but_retains_original_edges() -> Result<(), Failure> {
    let network = positive_graph::<Directed>(3, [(0, 1, 2.0), (1, 2, 3.0)])?;
    let reached = Paths::new(&network)
        .catchment(NodeIndex::new(2), |edge| *edge.weight(), |_, cost| cost, Catchment { direction: petgraph::Direction::Incoming, .. })?
        .get(NodeIndex::new(0))
        .ok_or(Location::caller())?;
    approx::assert_relative_eq!(reached.distance, 5.0);
    assert_eq!(reached.predecessors.iter().map(|edge| (edge.source(), edge.target(), edge.id())).collect::<Vec<_>>(), vec![(NodeIndex::new(0), NodeIndex::new(1), EdgeIndex::new(0))]);
    Ok(())
}

#[property_test]
fn radius_and_path_multiplicity_match_enumerated_bounded_simple_walks(
    #[strategy = proptest::collection::vec((0_usize..5, 0_usize..5, (1_u16..6, 0_u16..6)), 0..13)] edges: Vec<(usize, usize, (u16, u16))>,
    #[strategy = 0_u16..13] radius: u16,
) {
    let network = graph::<_, Directed>(5, edges);
    let origin = NodeIndex::new(0);
    let mut search = Paths::new(&network);
    let reached =
        search.catchment(origin, |edge| PositiveFinite::from(edge.weight().0), |edge, _| PositiveFinite::from(edge.weight().1), Catchment { radius: Some(PositiveFinite::from(radius)), .. })?;
    let mut pending = vec![(origin, 0_u32, 0_u32, 1_usize, None)];
    let mut wanted = iter::from_fn(|| {
        let (node, cost, extent, visited, last) = pending.pop()?;
        pending.extend(network.edges(node).filter_map(|edge| {
            let target = edge.target();
            let bit = 1 << target.index();
            let (step, span) = *edge.weight();
            let extent = extent + u32::from(span);
            (visited & bit == 0 && extent <= u32::from(radius)).then_some((target, cost + u32::from(step), extent, visited | bit, Some(edge.id())))
        }));
        Some((node, cost, extent, last))
    })
    .into_grouping_map_by(|&(node, ..)| node)
    .aggregate::<_, (u32, u32, u32, BTreeSet<EdgeIndex>)>(|prior, _, (_, cost, extent, last)| {
        Some(match prior {
            Some(held @ (best, ..)) if best < cost => held,
            Some((best, shortest, count, mut predecessors)) if best == cost => {
                predecessors.extend(last);
                (best, shortest.min(extent), count + 1, predecessors)
            }
            _ => (cost, extent, 1_u32, BTreeSet::from_iter(last)),
        })
    });
    reached.into_iter().try_for_each(|(node, found)| {
        let (cost, extent, count, predecessors) = wanted.remove(&node).ok_or_else(|| TestCaseError::fail(format!("unexpected reachable node {node:?}")))?;
        prop_assert_eq!([found.distance, found.extent, found.paths].map(f64::to_bits), [cost, extent, count].map(|value| f64::from(value).to_bits()));
        prop_assert_eq!(found.predecessors.iter().map(EdgeRef::id).collect::<BTreeSet<_>>(), predecessors);
        Ok(())
    })?;
    prop_assert!(wanted.is_empty(), "bounded walks missing for {:?}", wanted.keys().collect::<Vec<_>>());
}

#[test]
fn radius_pruning_uses_discovered_nodes_extent_even_when_distance_overflows() -> Result<(), Failure> {
    let largest_cost = as_const!(PositiveFinite, f64::MAX);
    let unit = PositiveFinite::from(1_u16);
    let network = graph::<_, Directed>(4, [(0, 1, (largest_cost, unit)), (1, 2, (largest_cost, unit)), (2, 3, (unit, unit))]);
    let mut search = Paths::new(&network);
    let reached = search.catchment(NodeIndex::new(0), |edge| edge.weight().0, |edge, _| edge.weight().1, Catchment {
        radius: Some(PositiveFinite::from(2_u16)),
        tolerance: Some(as_const!(StrictlyPositiveFinite, 0.1)),
        ..
    })?;
    let overflowed = reached.get(NodeIndex::new(2)).ok_or(Location::caller())?;
    assert_eq!(reached.into_iter().map(|(node, _)| node.index()).collect::<BTreeSet<_>>(), BTreeSet::from([0, 1, 2]));
    assert_eq!(overflowed.distance.to_bits(), f64::INFINITY.to_bits());
    approx::assert_relative_eq!(overflowed.extent, 2.0);
    approx::assert_relative_eq!(overflowed.paths, 1.0);
    Ok(())
}

#[test]
fn radius_rejects_cheaper_queued_path_without_losing_feasible_successors() -> Result<(), Failure> {
    let network = graph::<_, Directed>(5, [(0, 1, (5_u16, 1_u16)), (0, 2, (1, 1)), (2, 1, (1, 2)), (1, 3, (1, 1)), (3, 4, (1, 1))]);
    let mut search = Paths::new(&network);
    let got = search
        .catchment(NodeIndex::new(0), |edge| PositiveFinite::from(edge.weight().0), |edge, _| PositiveFinite::from(edge.weight().1), Catchment { radius: Some(PositiveFinite::from(2_u16)), .. })?;
    let target = got.get(NodeIndex::new(3)).ok_or(Location::caller())?;
    assert_eq!(got.into_iter().map(|(node, _)| node.index()).collect::<BTreeSet<_>>(), BTreeSet::from([0, 1, 2, 3]));
    assert_eq!([target.distance, target.extent].map(f64::to_bits), [6.0_f64, 2.0].map(f64::to_bits));
    Ok(())
}

#[rstest::rstest]
#[case::exact_shortest(None, 1.0, &[2])]
#[case::just_below_relative_limit(Some(0.049), 1.0, &[2])]
#[case::at_relative_limit(Some(0.05), 2.0, &[2, 3])]
fn tolerance_retains_eligible_paths_without_changing_minimum_cost(#[case] tolerance: Option<f64>, #[case] paths: f64, #[case] predecessors: &[usize]) -> Result<(), Failure> {
    let network = positive_graph::<Directed>(4, [(0, 1, 4.0), (0, 2, 4.0), (1, 3, 6.0), (2, 3, 6.5)])?;
    let target = Paths::new(&network)
        .catchment(NodeIndex::new(0), |edge| *edge.weight(), |_, cost| cost, Catchment { tolerance: tolerance.map(StrictlyPositiveFinite::new).transpose()?, .. })?
        .get(NodeIndex::new(3))
        .ok_or(Location::caller())?;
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
    let network = positive_graph::<Directed>(5, [(0, 1, 4.0), (0, 2, 4.0), (1, 3, 6.0), (2, 3, 6.5), (3, 4, 1.0)])?;
    let mut search = Paths::new(&network);
    let reached = search.catchment(NodeIndex::new(0), |edge| *edge.weight(), |_, cost| cost, Catchment {
        radius: radius.map(PositiveFinite::new).transpose()?,
        tolerance: Some(as_const!(StrictlyPositiveFinite, 0.05)),
        ..
    })?;
    approx::assert_relative_eq!(reached.get(NodeIndex::new(3)).ok_or(Location::caller())?.paths, 2.0);
    let target = reached.get(NodeIndex::new(4)).ok_or(Location::caller())?;
    approx::assert_relative_eq!(target.distance, 11.0);
    approx::assert_relative_eq!(target.extent, 11.0);
    approx::assert_relative_eq!(target.paths, paths);
    assert_eq!(target.predecessors.iter().map(EdgeRef::id).collect::<Vec<_>>(), vec![EdgeIndex::new(4)]);
    Ok(())
}

// --- [ROUTING]

#[test]
fn route_chooses_the_cheapest_parallel_leg_and_returns_no_reverse_route() -> Result<(), Failure> {
    let network = positive_graph::<Directed>(3, [(0, 1, 9.0), (0, 1, 2.0), (1, 2, 3.0), (0, 2, 8.0)])?;
    let [source, target] = [0, 2].map(NodeIndex::new);
    let between = |from, to| route(&network, from, |node| node == to, |edge| *edge.weight(), |_| typed_floats::tf64::ZERO);
    let forward = between(source, target)?.ok_or(Location::caller())?;
    approx::assert_relative_eq!(forward.distance, 5.0);
    assert_eq!(forward.steps.iter().map(EdgeRef::id).collect::<Vec<_>>(), [EdgeIndex::new(1), EdgeIndex::new(2)]);
    assert_eq!(between(target, source)?, None);
    Ok(())
}

#[rstest::rstest]
#[case::straight(0.0, 0.0)]
#[case::quarter_turn(45.0, 0.5)]
#[case::right_angle(90.0, 1.0)]
#[case::obtuse(135.0, 1.5)]
#[case::reversal(180.0, 2.0)]
fn segment_turns_measure_angle_in_right_angle_units(#[case] degrees: f64, #[case] expected: f64) -> Result<(), Failure> {
    let network = graph::<_, Directed>(3, [(0, 1, 0.0), (1, 2, degrees.to_radians())]);
    let segments = segments(&network, |edge| {
        let (sine, cosine) = edge.weight().sin_cos();
        [nalgebra::Unit::new_normalize(nalgebra::Vector2::new(cosine, sine)); 2]
    })?;
    assert_eq!(segments.node_weights().copied().collect::<BTreeSet<_>>(), BTreeSet::from([EdgeIndex::new(0), EdgeIndex::new(1)]));
    assert_eq!(segments.edge_count(), 1);
    let edge = segments.edge_references().next().ok_or(Location::caller())?;
    assert_eq!((segments[edge.source()], segments[edge.target()]), (EdgeIndex::new(0), EdgeIndex::new(1)));
    approx::assert_abs_diff_eq!(edge.weight().get(), expected, epsilon = 1.0e-12);
    Ok(())
}
