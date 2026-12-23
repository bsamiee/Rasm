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
use crate::fixtures::{GroundedNet, chain_network, grounded_network, nodal_residuals, span_network, star_network};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [ANALYTIC_EQUILIBRIUM]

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
    let expected = (0..=spans).map(f64::from).map(|x| Point3::new(x, 0.0, -(load / (2.0 * density)) * x * (width - x)));
    form.positions.iter().zip_eq(expected).for_each(|(position, expected)| {
        assert_abs_diff_eq!(position.coords.as_slice(), expected.coords.as_slice(), epsilon = 1.0e-12);
    });
    assert_abs_diff_eq!(form.reactions[0].z, load * (width - 1.0) * 0.5, epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.reactions[usize::from(spans)].z, form.reactions[0].z, epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.reactions[0].x, -density, epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.reactions[usize::from(spans)].x, density, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn harmonic_saddle_with_asymmetric_densities_has_exact_center() -> Result<(), NEVec<FormError>> {
    let corners = [Point3::new(0.0, 0.0, 0.0), Point3::new(2.0, 0.0, 1.0), Point3::new(2.0, 2.0, 0.0), Point3::new(0.0, 2.0, 1.0)];
    let network = star_network(corners, Vector3::zeros())?;
    let form = densities::equilibrium(&network, [1.0, 2.0, 3.0, 4.0].as_slice().into())?;
    assert_abs_diff_eq!(form.positions[corners.len()].coords.as_slice(), [1.0, 1.4, 0.6].as_slice(), epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn two_span_point_loaded_cable_matches_closed_form() -> Result<(), NEVec<FormError>> {
    let (density, load) = (4.5, 6.0);
    let network = span_network(Point3::origin(), Vector3::z() * -load)?;
    let form = densities::equilibrium(&network, [density; 2].as_slice().into())?;
    let expected_z = -load / (2.0 * density);
    let expected_len = 1.0_f64.hypot(expected_z);
    assert_abs_diff_eq!(form.positions[1].coords.as_slice(), [0.0, 0.0, expected_z].as_slice(), epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.lengths.as_slice(), [expected_len; 2].as_slice(), epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.forces.as_slice(), [density * expected_len; 2].as_slice(), epsilon = 1.0e-12);
    let reactions = [Vector3::new(-density, 0.0, load * 0.5), Vector3::zeros(), Vector3::new(density, 0.0, load * 0.5)];
    form.reactions.iter().zip_eq(reactions).for_each(|(actual, expected)| {
        assert_abs_diff_eq!(actual.as_slice(), expected.as_slice(), epsilon = 1.0e-12);
    });
    Ok(())
}

// --- [NETWORK_BOUNDARIES]

#[test]
fn all_support_network_preserves_positions_and_computes_exact_edge_reactions() -> Result<(), NEVec<FormError>> {
    let positions = [Point3::origin(), Point3::new(3.0, 4.0, 0.0)];
    let network = chain_network(positions.map(Node::Support))?;
    let form = densities::equilibrium(&network, [2.0].as_slice().into())?;
    assert_eq!(form.positions, positions);
    assert_abs_diff_eq!(form.lengths[0], 5.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(form.forces[0], 10.0, epsilon = 1.0e-12);
    let reaction = Vector3::new(6.0, 8.0, 0.0);
    form.reactions.iter().zip_eq([-reaction, reaction]).for_each(|(actual, expected)| {
        assert_abs_diff_eq!(actual.as_slice(), expected.as_slice(), epsilon = 1.0e-12);
    });
    Ok(())
}

#[test]
fn empty_network_is_an_empty_equilibrium() -> Result<(), NEVec<FormError>> {
    let network = Network::new(Vec::new(), Vec::new())?;
    let form = densities::equilibrium(&network, [].as_slice().into())?;
    assert_eq!(form, Form { positions: Vec::new(), forces: DVector::zeros(0), lengths: DVector::zeros(0), reactions: Vec::new() });
    Ok(())
}

// --- [CONSERVATION_AND_SCALING]

#[property_test]
fn equilibrium_satisfies_nodal_balance_global_conservation_and_scaling(#[strategy = grounded_network()] net: GroundedNet, #[strategy = 0.4_f64..4.5] scale: f64) -> Result<(), TestCaseError> {
    let GroundedNet { nodes, edges, densities } = net;
    let network = Network::new(nodes, edges).map_err(Failure::from)?;
    let values = DVectorView::from(densities.as_slice());
    let form = densities::equilibrium(&network, values).map_err(Failure::from)?;
    let [node_count, edge_count] = [network.nodes.len(), network.edges.len()];
    prop_assert_eq!([form.positions.len(), form.reactions.len(), form.lengths.len(), form.forces.len()], [node_count, node_count, edge_count, edge_count]);

    network.edges.iter().enumerate().try_for_each(|(edge, &[start, end])| {
        let length = (form.positions[start] - form.positions[end]).norm();
        prop_assert!((form.lengths[edge] - length).abs() < 1.0e-10, "length matches edge span at edge {edge}");
        prop_assert!(values[edge].mul_add(-length, form.forces[edge]).abs() < 1.0e-9, "force equals q*L at edge {edge}");
        Ok(())
    })?;

    let residuals = nodal_residuals(&network, &form);
    let (total_force, total_moment) = network.nodes.iter().enumerate().try_fold((Vector3::zeros(), Vector3::zeros()), |(force, moment), (index, &node)| {
        let residual = residuals.column(index);
        prop_assert!((form.reactions[index] - residual).norm() < 1.0e-10, "node {index} reports its signed force imbalance");
        let external = match node {
            Node::Support(position) => {
                prop_assert_eq!(form.positions[index], position);
                form.reactions[index]
            }
            Node::Free { load, .. } => {
                prop_assert!(residual.norm() < 1.0e-10, "free node {index} balances its applied load");
                load
            }
        };
        Ok::<_, TestCaseError>((force + external, moment + form.positions[index].coords.cross(&external)))
    })?;
    prop_assert!(total_force.norm() < 1.0e-9, "global force balance: {total_force:?}");
    prop_assert!(total_moment.norm() < 1.0e-9, "global moment balance: {total_moment:?}");

    let unloaded_nodes = network
        .nodes
        .iter()
        .copied()
        .map(|node| match node {
            Node::Support(_) => node,
            Node::Free { position, .. } => Node::Free { position, load: Vector3::zeros() },
        })
        .collect();
    let unloaded = Network::new(unloaded_nodes, network.edges.clone()).map_err(Failure::from)?;
    let mut unloaded_workspace = densities::Workspace::new(&unloaded)?;
    let harmonic = unloaded_workspace.positions(values).map_err(Failure::from)?.to_vec();
    let scaled_values = values * scale;
    let scaled_harmonic = unloaded_workspace.positions(scaled_values.as_view()).map_err(Failure::from)?;
    harmonic.iter().zip_eq(scaled_harmonic).try_for_each(|(base, scaled)| {
        prop_assert!((base - scaled).norm() < 1.0e-9, "unloaded form is invariant under uniform density scaling");
        Ok(())
    })?;

    let mut loaded_workspace = densities::Workspace::new(&network)?;
    [(scale, scaled_values.as_view()), (1.0, values)].into_iter().try_for_each(|(factor, weights)| {
        let positions = loaded_workspace.positions(weights).map_err(Failure::from)?;
        positions.iter().zip_eq(&harmonic).zip_eq(&form.positions).try_for_each(|((actual, &harmonic_position), loaded)| {
            let expected = harmonic_position + (loaded - harmonic_position) / factor;
            prop_assert!((actual - expected).norm() < 1.0e-9, "load displacement scales inversely with density at factor {factor}");
            Ok(())
        })
    })
}
