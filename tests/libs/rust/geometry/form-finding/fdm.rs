use core::iter;

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use nalgebra::{DVector, DVectorView, Point3, Vector3};
use nonempty_collections::NEVec;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_form_finding::{Form, FormError, Network, Node, densities};
use rstest::rstest;

use crate::errors::Failure;
use crate::{GroundedNet, chain_network, grounded_network, span_network, star_network};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn two_span_point_loaded_cable_matches_closed_form() -> Result<(), NEVec<FormError>> {
    let (density, load) = (4.5, 6.0);
    let network = span_network(Point3::origin(), Vector3::z() * -load)?;
    let form = densities::equilibrium(&network, DVectorView::from_slice(&[density; 2], 2))?;
    let expected_z = -load / (2.0 * density);
    let expected_len = 1.0_f64.hypot(expected_z);
    assert_abs_diff_eq!(form.positions[1].coords.as_slice(), [0.0, 0.0, expected_z].as_slice(), epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.lengths[0], expected_len, epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.forces[0], density * expected_len, epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.reactions[0].as_slice(), [-density, 0.0, load * 0.5].as_slice(), epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.reactions[2].as_slice(), [density, 0.0, load * 0.5].as_slice(), epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.reactions[1].as_slice(), [0.0, 0.0, 0.0].as_slice(), epsilon = 1.0e-12);
    Ok(())
}

#[rstest]
#[case::hanging_tension(2.0, 1.5)]
#[case::funicular_compression(-2.0, 1.5)]
fn discrete_parabolic_funicular_matches_exact_quadratic(#[case] density: f64, #[case] load: f64) -> Result<(), NEVec<FormError>> {
    let spans = 6_u16;
    let width = f64::from(spans);
    let free = Node::Free { position: Point3::origin(), load: Vector3::z() * -load };
    let nodes = iter::once(Node::Support(Point3::origin())).chain(iter::repeat_n(free, usize::from(spans - 1))).chain([Node::Support(Point3::new(width, 0.0, 0.0))]);
    let network = chain_network(nodes)?;
    let form = densities::equilibrium(&network, DVector::from_element(usize::from(spans), density).as_view())?;
    assert_eq!(form.positions.len(), usize::from(spans + 1));
    iter::zip((1..spans).map(f64::from), form.positions.iter().skip(1)).for_each(|(forward, position)| {
        let backward = width - forward;
        let expected_z = -(load / (2.0 * density)) * forward * backward;
        assert_abs_diff_eq!(position.x, forward, epsilon = 1.0e-12);
        assert_abs_diff_eq!(position.z, expected_z, epsilon = 1.0e-12);
    });
    Ok(())
}

#[test]
fn harmonic_saddle_with_asymmetric_densities_has_exact_center() -> Result<(), NEVec<FormError>> {
    let corners = [Point3::new(0.0, 0.0, 0.0), Point3::new(2.0, 0.0, 1.0), Point3::new(2.0, 2.0, 0.0), Point3::new(0.0, 2.0, 1.0)];
    let weights = [1.0, 2.0, 3.0, 4.0];
    let network = star_network(corners, Vector3::zeros())?;
    let form = densities::equilibrium(&network, DVectorView::from_slice(&weights, weights.len()))?;
    let expected = Vector3::new(1.0, 1.4, 0.6);
    assert_abs_diff_eq!(form.positions[4].coords.as_slice(), expected.as_slice(), epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn all_support_network_preserves_positions_and_computes_exact_edge_reactions() -> Result<(), NEVec<FormError>> {
    let positions = [Point3::origin(), Point3::new(3.0, 4.0, 0.0)];
    let network = chain_network(positions.map(Node::Support))?;
    let form = densities::equilibrium(&network, DVectorView::from_slice(&[2.0], 1))?;
    assert_eq!(form.positions, positions);
    assert_abs_diff_eq!(form.lengths[0], 5.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.forces[0], 10.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.reactions[0].as_slice(), [-6.0, -8.0, 0.0].as_slice(), epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.reactions[1].as_slice(), [6.0, 8.0, 0.0].as_slice(), epsilon = 1.0e-12);
    Ok(())
}

#[property_test]
fn equilibrium_satisfies_nodal_balance_global_conservation_and_scaling(#[strategy = grounded_network()] net: GroundedNet, #[strategy = 0.4_f64..4.5] scale: f64) -> Result<(), TestCaseError> {
    let network = Network::new(net.nodes.clone(), net.edges.clone()).map_err(Failure::from)?;
    let values = DVectorView::from_slice(&net.densities, net.densities.len());
    let form = densities::equilibrium(&network, values).map_err(Failure::from)?;

    prop_assert_eq!(form.positions.len(), net.nodes.len());
    prop_assert_eq!(form.reactions.len(), net.nodes.len());
    prop_assert_eq!(form.lengths.len(), net.edges.len());
    prop_assert_eq!(form.forces.len(), net.edges.len());
    let contributions = net
        .edges
        .iter()
        .enumerate()
        .map(|(edge_index, &[start, end])| {
            let span = form.positions[start] - form.positions[end];
            let length = span.norm();
            let density = values[edge_index];
            prop_assert!((form.lengths[edge_index] - length).abs() < 1.0e-10, "length matches edge span");
            prop_assert!(density.mul_add(-length, form.forces[edge_index]).abs() < 1.0e-9, "force equals q*L");
            let force = span * density;
            Ok([(start, force), (end, -force)])
        })
        .collect::<Result<Vec<_>, TestCaseError>>()?;
    let incident_forces = contributions.into_iter().flatten().into_grouping_map().sum();

    let (total_force, total_moment) = net.nodes.iter().enumerate().try_fold((Vector3::zeros(), Vector3::zeros()), |(force_acc, moment_acc), (index, &node)| {
        let internal = incident_forces.get(&index).copied().unwrap_or_else(Vector3::zeros);
        let external = match node {
            Node::Support(position) => {
                prop_assert_eq!(form.positions[index], position);
                prop_assert!((form.reactions[index] - internal).norm() < 1.0e-10, "support {index} balances incident members");
                Vector3::zeros()
            }
            Node::Free { load, .. } => {
                prop_assert!((load - internal).norm() < 1.0e-10, "free node {index} in nodal equilibrium");
                prop_assert!(form.reactions[index].norm() < 1.0e-10, "free node {index} carries no support reaction");
                load
            }
        };
        let net_nodal = form.reactions[index] + external;
        Ok::<_, TestCaseError>((force_acc + net_nodal, moment_acc + form.positions[index].coords.cross(&net_nodal)))
    })?;
    prop_assert!(total_force.norm() < 1.0e-9, "global force balance: {total_force:?}");
    prop_assert!(total_moment.norm() < 1.0e-9, "global moment balance: {total_moment:?}");

    let unloaded_nodes: Vec<Node> = net
        .nodes
        .iter()
        .map(|&node| match node {
            Node::Support(pos) => Node::Support(pos),
            Node::Free { position, .. } => Node::Free { position, load: Vector3::zeros() },
        })
        .collect();
    let unloaded = Network::new(unloaded_nodes, net.edges).map_err(Failure::from)?;
    let base = densities::equilibrium(&unloaded, values).map_err(Failure::from)?;
    let scaled = densities::equilibrium(&unloaded, (values * scale).as_view()).map_err(Failure::from)?;
    prop_assert_eq!(base.positions.len(), net.nodes.len());
    prop_assert_eq!(scaled.positions.len(), net.nodes.len());
    iter::zip(&base.positions, &scaled.positions).try_for_each(|(first, second)| {
        prop_assert!((first - second).norm() < 1.0e-9, "unloaded form invariant under uniform density scaling");
        Ok(())
    })
}

#[test]
fn empty_network_is_an_empty_equilibrium() -> Result<(), NEVec<FormError>> {
    let network = Network::new(Vec::new(), Vec::new())?;
    let form = densities::equilibrium(&network, DVectorView::from_slice(&[], 0))?;
    assert_eq!(form, Form { positions: Vec::new(), forces: DVector::zeros(0), lengths: DVector::zeros(0), reactions: Vec::new() });
    Ok(())
}
