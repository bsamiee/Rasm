use core::assert_matches;
use std::collections::{BTreeMap, BTreeSet};

use leiden_rs::LeidenConfig;
use petgraph::Undirected;
use petgraph::graph::NodeIndex;
use rasm_graphs::networks::partition::{Trace, communities};
use rstest::rstest;
use typed_floats::tf64::PositiveFinite;

use super::graph;
use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::full_unique(&[(0, 9), (1, 12), (2, 29)])]
#[case::partial_unique(&[(1, 12)])]
#[case::shared_initial(&[(0, 9), (1, 9)])]
fn explicit_initial_membership_keeps_history_trace(#[case] labels: &[(usize, usize)]) -> Result<(), Failure> {
    let network = graph::<_, Undirected>(3, [(0, 1, 1_u16), (1, 2, 2_u16)]);
    let initial = labels.iter().map(|&(node, label)| (NodeIndex::new(node), label)).collect();
    let result = communities(&network, &initial, |edge| PositiveFinite::from(*edge.weight()), |_| PositiveFinite::from(1_u16), LeidenConfig {
        seed: Some(17),
        track_quality_history: true,
        ..LeidenConfig::default()
    })?;
    assert_matches!(
        &result.trace,
        Trace::History(history) if history.last().is_some_and(|quality| quality.abs() <= 1.0e-12),
        "explicit membership {initial:?} needs the converged optimization history"
    );
    assert_eq!(result.membership.keys().copied().collect::<Vec<_>>(), Vec::from_fn(3, NodeIndex::new));
    assert_eq!(result.membership.values().copied().collect::<BTreeSet<_>>().len(), 1, "all nodes in the connected weighted path form one modularity-maximizing cluster");
    approx::assert_abs_diff_eq!(result.quality, 0.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn empty_network_returns_zero_quality_hierarchy() -> Result<(), Failure> {
    let network = graph::<u16, Undirected>(0, []);
    let result = communities(&network, &BTreeMap::new(), |edge| PositiveFinite::from(*edge.weight()), |_| PositiveFinite::from(1_u16), LeidenConfig::default())?;
    assert_eq!(result.membership, BTreeMap::new());
    assert_eq!(result.quality.to_bits(), 0.0_f64.to_bits());
    assert_eq!(result.trace, Trace::Levels(vec![(BTreeMap::new(), 0.0)]));
    Ok(())
}
