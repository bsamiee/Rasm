use approx::assert_abs_diff_eq;
use nalgebra::{DVector, Point3, Vector3};
use proptest::collection::vec;
use proptest::prelude::Strategy as _;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, property_test};
use rasm_form_finding::{Network, Node, densities};
use rstest::rstest;

use crate::Failure;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct RandomNet {
    nodes: Vec<Node>,
    edges: Vec<[usize; 2]>,
    densities: Vec<f64>,
    scale: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn unique_edges(base: Vec<[usize; 2]>, extra: Vec<(usize, usize)>) -> Vec<[usize; 2]> {
    extra.into_iter().fold(base, |mut edges, (start, end)| {
        let novel = start != end && !edges.contains(&[start, end]) && !edges.contains(&[end, start]);
        novel.then(|| edges.push([start, end]));
        edges
    })
}

fn random_network() -> impl proptest::strategy::Strategy<Value = RandomNet> {
    (2_usize..=4, 1_usize..=4).prop_flat_map(|(supports, free)| {
        let total = supports + free;
        let support_positions = vec((-5.0_f64..5.0, -5.0_f64..5.0, -5.0_f64..5.0), supports);
        let free_loads = vec((-4.0_f64..4.0, -4.0_f64..4.0, -4.0_f64..4.0), free);
        let extra_edges = vec((0_usize..total, 0_usize..total), 0..=4);
        let densities = vec(0.3_f64..12.0, free + 4);
        let scale = 0.4_f64..4.5;
        (support_positions, free_loads, extra_edges, densities, scale).prop_map(move |(support_positions, free_loads, extra_edges, densities, scale)| {
            let nodes: Vec<Node> = support_positions
                .into_iter()
                .map(|(px, py, pz)| Node::Support(Point3::new(px, py, pz)))
                .chain(free_loads.into_iter().map(|(fx, fy, fz)| Node::Free { position: Point3::origin(), load: Vector3::new(fx, fy, fz) }))
                .collect();
            let base: Vec<[usize; 2]> = (0..free).map(|offset| [offset % supports, supports + offset]).collect();
            let edges = unique_edges(base, extra_edges);
            let edge_count = edges.len();
            RandomNet { nodes, edges, densities: densities.into_iter().take(edge_count).collect(), scale }
        })
    })
}

#[rstest]
#[case::unit_density(1.0, 2.0)]
#[case::stiff_density(4.5, 6.0)]
#[case::asymmetric_load(2.5, 7.5)]
fn two_span_point_loaded_cable_matches_closed_form(#[case] density: f64, #[case] load: f64) -> Result<(), Failure> {
    let network = Network::new(
        vec![
            Node::Support(Point3::new(-1.0, 0.0, 0.0)),
            Node::Free { position: Point3::origin(), load: Vector3::new(0.0, 0.0, -load) },
            Node::Support(Point3::new(1.0, 0.0, 0.0)),
        ],
        vec![[0, 1], [1, 2]],
    )?;
    let form = densities::equilibrium(&network, DVector::from_vec(vec![density, density]).as_view())?;
    let expected_z = -load / (2.0 * density);
    let expected_len = 1.0_f64.hypot(expected_z);
    assert_abs_diff_eq!(form.positions[1].coords.as_slice(), [0.0, 0.0, expected_z].as_slice(), epsilon = 1e-12);
    assert_abs_diff_eq!(form.lengths[0], expected_len, epsilon = 1e-12);
    assert_abs_diff_eq!(form.forces[0], density * expected_len, epsilon = 1e-12);
    assert_abs_diff_eq!(form.reactions[0].as_slice(), [-density, 0.0, load * 0.5].as_slice(), epsilon = 1e-12);
    assert_abs_diff_eq!(form.reactions[2].as_slice(), [density, 0.0, load * 0.5].as_slice(), epsilon = 1e-12);
    assert_abs_diff_eq!(form.reactions[1].as_slice(), [0.0, 0.0, 0.0].as_slice(), epsilon = 1e-12);
    Ok(())
}

#[rstest]
#[case::hanging_tension(2.0, 1.5)]
#[case::funicular_compression(-2.0, 1.5)]
fn discrete_parabolic_funicular_matches_exact_quadratic(#[case] density: f64, #[case] load: f64) -> Result<(), Failure> {
    let interior = 5_usize;
    let nodes = (0..=interior + 1)
        .map(|index| match index {
            0 => Node::Support(Point3::new(0.0, 0.0, 0.0)),
            last if last == interior + 1 => Node::Support(Point3::new(f64::from(u32::try_from(last).unwrap_or(0)), 0.0, 0.0)),
            mid => Node::Free {
                position: Point3::new(f64::from(u32::try_from(mid).unwrap_or(0)), 0.0, 0.0),
                load: Vector3::new(0.0, 0.0, -load),
            },
        })
        .collect();
    let edges: Vec<[usize; 2]> = (0..=interior).map(|index| [index, index + 1]).collect();
    let network = Network::new(nodes, edges)?;
    let form = densities::equilibrium(&network, DVector::from_element(interior + 1, density).as_view())?;
    for (slot, position) in form.positions.iter().enumerate().take(interior + 1).skip(1) {
        let forward = f64::from(u32::try_from(slot).unwrap_or(0));
        let backward = f64::from(u32::try_from(interior + 1 - slot).unwrap_or(0));
        let expected_z = -(load / (2.0 * density)) * forward * backward;
        assert_abs_diff_eq!(position.x, forward, epsilon = 1e-12);
        assert_abs_diff_eq!(position.z, expected_z, epsilon = 1e-12);
    }
    Ok(())
}

#[test]
fn harmonic_saddle_with_asymmetric_densities_is_weighted_average() -> Result<(), Failure> {
    let corners = [Point3::new(0.0, 0.0, 0.0), Point3::new(2.0, 0.0, 1.0), Point3::new(2.0, 2.0, 0.0), Point3::new(0.0, 2.0, 1.0)];
    let weights = [1.0, 2.0, 3.0, 4.0];
    let mut nodes: Vec<Node> = corners.into_iter().map(Node::Support).collect();
    nodes.push(Node::Free { position: Point3::origin(), load: Vector3::zeros() });
    let network = Network::new(nodes, vec![[0, 4], [1, 4], [2, 4], [3, 4]])?;
    let form = densities::equilibrium(&network, DVector::from_column_slice(&weights).as_view())?;
    let expected = corners.into_iter().zip(weights).fold(Vector3::zeros(), |acc, (corner, weight)| acc + corner.coords * weight) / weights.iter().sum::<f64>();
    assert_abs_diff_eq!(form.positions[4].coords.as_slice(), expected.as_slice(), epsilon = 1e-12);
    Ok(())
}

#[test]
fn all_support_network_preserves_positions_and_computes_exact_edge_reactions() -> Result<(), Failure> {
    let network = Network::new(vec![Node::Support(Point3::new(0.0, 0.0, 0.0)), Node::Support(Point3::new(3.0, 4.0, 0.0))], vec![[0, 1]])?;
    let form = densities::equilibrium(&network, DVector::from_vec(vec![2.0]).as_view())?;
    assert_abs_diff_eq!(form.lengths[0], 5.0, epsilon = 1e-12);
    assert_abs_diff_eq!(form.forces[0], 10.0, epsilon = 1e-12);
    assert_abs_diff_eq!(form.reactions[0].as_slice(), [-6.0, -8.0, 0.0].as_slice(), epsilon = 1e-12);
    assert_abs_diff_eq!(form.reactions[1].as_slice(), [6.0, 8.0, 0.0].as_slice(), epsilon = 1e-12);
    Ok(())
}

#[property_test]
fn equilibrium_satisfies_nodal_balance_global_conservation_and_scaling(#[strategy = random_network()] net: RandomNet) -> Result<(), TestCaseError> {
    let network = Network::new(net.nodes.clone(), net.edges.clone()).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let values = DVector::from_vec(net.densities.clone());
    let form = densities::equilibrium(&network, values.as_view()).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;

    let mut internal = vec![Vector3::zeros(); net.nodes.len()];
    for (edge_index, &[start, end]) in net.edges.iter().enumerate() {
        let span = form.positions[start] - form.positions[end];
        let length = span.norm();
        prop_assert!((form.lengths[edge_index] - length).abs() < 1e-10, "length matches edge span");
        let expected_force = values[edge_index] * length;
        prop_assert!((form.forces[edge_index] - expected_force).abs() < 1e-9, "force equals q*L");
        internal[start] += span * values[edge_index];
        internal[end] -= span * values[edge_index];
    }

    let (total_force, total_moment) = net.nodes.iter().enumerate().try_fold((Vector3::zeros(), Vector3::zeros()), |(force_acc, moment_acc), (index, node)| {
        let external = match *node {
            Node::Support(_) => Vector3::zeros(),
            Node::Free { load, .. } => {
                prop_assert!((load - internal[index]).norm() < 1e-9, "free node {index} in nodal equilibrium");
                load
            }
        };
        let net_nodal = form.reactions[index] + external;
        Ok::<_, TestCaseError>((force_acc + net_nodal, moment_acc + form.positions[index].coords.cross(&net_nodal)))
    })?;
    prop_assert!(total_force.norm() < 1e-8, "global force balance: {total_force:?}");
    prop_assert!(total_moment.norm() < 1e-7, "global moment balance: {total_moment:?}");

    let unloaded_nodes: Vec<Node> = net
        .nodes
        .iter()
        .map(|node| match *node {
            Node::Support(pos) => Node::Support(pos),
            Node::Free { position, .. } => Node::Free { position, load: Vector3::zeros() },
        })
        .collect();
    let unloaded = Network::new(unloaded_nodes, net.edges).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let base = densities::equilibrium(&unloaded, values.as_view()).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let scaled_values = &values * net.scale;
    let scaled = densities::equilibrium(&unloaded, scaled_values.as_view()).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    for (first, second) in base.positions.iter().zip(&scaled.positions) {
        prop_assert!((first - second).norm() < 1e-9, "unloaded form invariant under uniform density scaling");
    }
    Ok(())
}
