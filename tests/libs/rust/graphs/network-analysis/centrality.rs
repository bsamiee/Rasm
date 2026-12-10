use core::assert_matches;
use core::num::NonZero;
use std::collections::BTreeMap;

use approx::assert_abs_diff_eq;
use petgraph::graph::NodeIndex;
use petgraph::{Directed, Direction, Undirected};
use rasm_network_analysis::{Catchment, Centrality, Convergence, NetworkError, eigenvector, geodesic, katz};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::PositiveFinite;

use crate::{Failure, graph};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn catchment() -> Catchment { Catchment { radius: None, tolerance: None, direction: Direction::Outgoing } }

fn convergence() -> Convergence { Convergence { max_iter: NonZero::new(1000), tol: Some(as_const!(StrictlyPositiveFinite, 1.0e-12)) } }

#[track_caller]
fn assert_scores(actual: &BTreeMap<NodeIndex, Centrality>, expected: &[[f64; 4]]) {
    assert_eq!(actual.keys().copied().collect::<Vec<_>>(), (0..expected.len()).map(NodeIndex::new).collect::<Vec<_>>());
    for (index, &[reach, farness, gravity, betweenness]) in expected.iter().enumerate() {
        let got = actual[&NodeIndex::new(index)];
        assert_abs_diff_eq!(got.reach, reach, epsilon = 1.0e-12);
        assert_abs_diff_eq!(got.farness, farness, epsilon = 1.0e-12);
        assert_abs_diff_eq!(got.gravity, gravity, epsilon = 1.0e-12);
        assert_abs_diff_eq!(got.betweenness, betweenness, epsilon = 1.0e-12);
    }
}

#[rstest]
#[case::path(&[(0, 1), (1, 2), (2, 3)], &[[3.0, 6.0, 11.0 / 6.0, 0.0], [3.0, 4.0, 2.5, 2.0], [3.0, 4.0, 2.5, 2.0], [3.0, 6.0, 11.0 / 6.0, 0.0]])]
#[case::star(&[(0, 1), (0, 2), (0, 3), (0, 4)], &[[4.0, 4.0, 4.0, 6.0], [4.0, 7.0, 2.5, 0.0], [4.0, 7.0, 2.5, 0.0], [4.0, 7.0, 2.5, 0.0], [4.0, 7.0, 2.5, 0.0]])]
#[case::cycle(&[(0, 1), (1, 2), (2, 3), (3, 0)], &[[3.0, 4.0, 2.5, 0.5]; 4])]
fn geodesic_matches_analytical_undirected_brandes_scores(#[case] edges: &[(usize, usize)], #[case] expected: &[[f64; 4]]) -> Result<(), Failure> {
    let network = graph::<_, Undirected>(expected.len(), &edges.iter().map(|&(left, right)| (left, right, 1_u16)).collect::<Vec<_>>());
    let actual = geodesic(&network, network.node_indices(), |edge| PositiveFinite::from(*edge.weight()), |_, cost| cost, |_| PositiveFinite::from(1_u16), f64::recip, catchment())?;
    assert_scores(&actual, expected);
    Ok(())
}

#[test]
fn diamond_splits_directed_betweenness_equally_between_two_shortest_paths() -> Result<(), Failure> {
    let network = graph::<_, Directed>(4, &[(0, 1, 1_u16), (0, 2, 1_u16), (1, 3, 1_u16), (2, 3, 1_u16)]);
    let actual = geodesic(&network, network.node_indices(), |edge| PositiveFinite::from(*edge.weight()), |_, cost| cost, |_| PositiveFinite::from(1_u16), f64::recip, catchment())?;
    assert_scores(&actual, &[[3.0, 4.0, 2.5, 0.0], [1.0, 1.0, 1.0, 0.5], [1.0, 1.0, 1.0, 0.5], [0.0; 4]]);
    Ok(())
}

#[test]
fn eigenvector_of_star_satisfies_unit_norm_and_analytic_eigenpair() -> Result<(), Failure> {
    let network = graph::<_, Undirected>(5, &[(0, 1, 1_u16), (0, 2, 1_u16), (0, 3, 1_u16), (0, 4, 1_u16)]);
    let scores = eigenvector(&network, |edge| PositiveFinite::from(*edge.weight()), Direction::Outgoing, convergence())?;
    assert_abs_diff_eq!(scores[&NodeIndex::new(0)], 0.5_f64.sqrt(), epsilon = 1.0e-10);
    for node in (1..5).map(NodeIndex::new) {
        assert_abs_diff_eq!(scores[&node], 0.125_f64.sqrt(), epsilon = 1.0e-10);
    }
    Ok(())
}

#[rstest]
#[case::incoming(Direction::Incoming, [1.0, 2.2, 4.66])]
#[case::outgoing(Direction::Outgoing, [1.64, 3.2, 4.0])]
fn katz_matches_triangular_linear_system(#[case] direction: Direction, #[case] expected: [f64; 3]) -> Result<(), Failure> {
    let network = graph::<_, Directed>(3, &[(0, 1, 2_u16), (1, 2, 3_u16)]);
    let scores = katz(&network, |edge| PositiveFinite::from(*edge.weight()), |node| PositiveFinite::from([1_u16, 2, 4][node.index()]), as_const!(PositiveFinite, 0.1), direction, convergence())?;
    let norm = expected.iter().map(|value| value * value).sum::<f64>().sqrt();
    for (node, value) in expected.into_iter().enumerate() {
        assert_abs_diff_eq!(scores[&NodeIndex::new(node)], value / norm, epsilon = 1.0e-10);
    }
    Ok(())
}

#[test]
fn power_iterations_report_requested_convergence_limit() {
    let network = graph::<_, Undirected>(3, &[(0, 1, 1_u16), (1, 2, 4_u16)]);
    let convergence = Convergence { max_iter: NonZero::new(1), tol: Some(as_const!(StrictlyPositiveFinite, 1.0e-15)) };
    let spectral = eigenvector(&network, |edge| PositiveFinite::from(*edge.weight()), Direction::Outgoing, convergence);
    assert_matches!(spectral, Err(NetworkError::Unconverged { convergence: reported }) if reported == convergence);
    let attenuated = katz(&network, |edge| PositiveFinite::from(*edge.weight()), |_| PositiveFinite::from(1_u16), as_const!(PositiveFinite, 0.1), Direction::Outgoing, convergence);
    assert_matches!(attenuated, Err(NetworkError::Unconverged { convergence: reported }) if reported == convergence);
}

#[test]
fn geodesic_weights_destination_metrics_and_origin_to_destination_betweenness() -> Result<(), Failure> {
    let network = graph::<_, Directed>(3, &[(0, 1, 2_u16), (1, 2, 3_u16)]);
    let actual =
        geodesic(&network, [NodeIndex::new(0)], |edge| PositiveFinite::from(*edge.weight()), |_, cost| cost, |node| PositiveFinite::from([2_u16, 3, 5][node.index()]), f64::recip, catchment())?;
    assert_scores(&actual, &[[8.0, 31.0, 2.5, 0.0], [0.0, 0.0, 0.0, 10.0], [0.0; 4]]);
    Ok(())
}
