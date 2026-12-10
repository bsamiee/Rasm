use core::num::NonZero;

use approx::assert_abs_diff_eq;
use nalgebra::{DVector, Point3, Vector3};
use proptest::collection::vec;
use proptest::prelude::Strategy as _;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, property_test};
use rasm_form_finding::relaxation::{Member, Response};
use rasm_form_finding::{Network, Node, densities, relaxation};
use rstest::rstest;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::Failure;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct CrossNet {
    nodes: Vec<Node>,
    edges: Vec<[usize; 2]>,
    stiffnesses: Vec<f64>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn unique_edges(base: Vec<[usize; 2]>, extra: Vec<(usize, usize)>) -> Vec<[usize; 2]> {
    extra.into_iter().fold(base, |mut edges, (start, end)| {
        let novel = start != end && !edges.contains(&[start, end]) && !edges.contains(&[end, start]);
        novel.then(|| edges.push([start, end]));
        edges
    })
}

fn cross_solver_network() -> impl proptest::strategy::Strategy<Value = CrossNet> {
    (2_usize..=3, 1_usize..=3).prop_flat_map(|(supports, free)| {
        let total = supports + free;
        let support_positions = vec((-4.0_f64..4.0, -4.0_f64..4.0, -4.0_f64..4.0), supports);
        let free_loads = vec((-3.0_f64..3.0, -3.0_f64..3.0, -3.0_f64..3.0), free);
        let extra = vec((0_usize..total, 0_usize..total), 0..=3);
        let stiffnesses = vec(0.5_f64..8.0, free + 3);
        (support_positions, free_loads, extra, stiffnesses).prop_map(move |(support_positions, free_loads, extra, stiffnesses)| {
            let nodes: Vec<Node> = support_positions
                .into_iter()
                .map(|(px, py, pz)| Node::Support(Point3::new(px, py, pz)))
                .chain(free_loads.into_iter().map(|(fx, fy, fz)| Node::Free { position: Point3::origin(), load: Vector3::new(fx, fy, fz) }))
                .collect();
            let base: Vec<[usize; 2]> = (0..free).map(|offset| [offset % supports, supports + offset]).collect();
            let edges = unique_edges(base, extra);
            let edge_count = edges.len();
            CrossNet { nodes, edges, stiffnesses: stiffnesses.into_iter().take(edge_count).collect() }
        })
    })
}

#[rstest]
#[case::hanging_tension(10.0, 2.0, -5.0, -2.5)]
#[case::compressed_bar(10.0, 2.0, 5.0, -1.5)]
fn vertical_spring_bar_matches_hookes_law(#[case] stiffness: f64, #[case] rest: f64, #[case] load_z: f64, #[case] expected_z: f64) -> Result<(), Failure> {
    let network = Network::new(
        vec![
            Node::Support(Point3::origin()),
            Node::Free { position: Point3::new(0.0, 0.0, -1.8), load: Vector3::new(0.0, 0.0, load_z) },
        ],
        vec![[0, 1]],
    )?;
    let members = [Member { stiffness, rest, response: Response::Bar }];
    let form = relaxation::equilibrium(&network, &members, StrictlyPositiveFinite::try_from(1e-10)?, NonZero::new(5_000).ok_or(Failure::Missing("steps"))?)?;
    assert_abs_diff_eq!(form.positions[1].z, expected_z, epsilon = 1e-8);
    assert_abs_diff_eq!(form.forces[0], -load_z, epsilon = 1e-8);
    Ok(())
}

#[test]
fn cable_goes_slack_and_strut_resists_only_compression() -> Result<(), Failure> {
    let network = Network::new(
        vec![
            Node::Support(Point3::new(-1.0, 0.0, 0.0)),
            Node::Free { position: Point3::new(0.0, 0.0, 0.2), load: Vector3::new(0.0, 0.0, -1.0) },
            Node::Support(Point3::new(1.0, 0.0, 0.0)),
            Node::Support(Point3::new(0.0, 0.0, -2.0)),
        ],
        vec![[0, 1], [1, 2], [1, 3]],
    )?;
    let tolerance = StrictlyPositiveFinite::try_from(1e-9)?;
    let steps = NonZero::new(5_000).ok_or(Failure::Missing("steps"))?;
    let members = [
        Member { stiffness: 10.0, rest: 3.0, response: Response::Cable },
        Member { stiffness: 10.0, rest: 3.0, response: Response::Cable },
        Member { stiffness: 10.0, rest: 2.5, response: Response::Strut },
    ];
    let form = relaxation::equilibrium(&network, &members, tolerance, steps)?;
    assert_abs_diff_eq!(form.forces[0], 0.0, epsilon = 1e-10);
    assert_abs_diff_eq!(form.forces[1], 0.0, epsilon = 1e-10);
    assert_abs_diff_eq!(form.forces[2], -1.0, epsilon = 1e-8);
    assert_abs_diff_eq!(form.positions[1].z, 0.4, epsilon = 1e-8);
    Ok(())
}

#[test]
fn nonlinear_two_bar_arch_matches_independent_newton_root() -> Result<(), Failure> {
    let (stiffness, rest, load) = (15.0_f64, 1.4_f64, 1.2_f64);
    let network = Network::new(
        vec![
            Node::Support(Point3::new(-1.0, 0.0, 0.0)),
            Node::Free { position: Point3::new(0.0, 0.0, 0.8), load: Vector3::new(0.0, 0.0, -load) },
            Node::Support(Point3::new(1.0, 0.0, 0.0)),
        ],
        vec![[0, 1], [1, 2]],
    )?;
    let members = [
        Member { stiffness, rest, response: Response::Bar },
        Member { stiffness, rest, response: Response::Bar },
    ];
    let form = relaxation::equilibrium(&network, &members, StrictlyPositiveFinite::try_from(1e-11)?, NonZero::new(10_000).ok_or(Failure::Missing("steps"))?)?;
    let expected_z = (0..30).fold(0.8_f64, |height, _| {
        let len = 1.0_f64.hypot(height);
        let residual = (2.0 * stiffness * (1.0 - rest / len)).mul_add(height, load);
        let slope = 2.0 * stiffness * (1.0 - rest / (len * len * len));
        height - residual / slope
    });
    assert_abs_diff_eq!(form.positions[1].z, expected_z, epsilon = 1e-9);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(48))]
fn zero_rest_bar_relaxation_matches_force_density_method(#[strategy = cross_solver_network()] net: CrossNet) -> Result<(), TestCaseError> {
    let network = Network::new(net.nodes, net.edges).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let values = DVector::from_vec(net.stiffnesses.clone());
    let fdm = densities::equilibrium(&network, values.as_view()).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let members: Vec<Member> = net.stiffnesses.into_iter().map(|stiffness| Member { stiffness, rest: 0.0, response: Response::Bar }).collect();
    let tolerance = StrictlyPositiveFinite::try_from(1e-9).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let steps = NonZero::new(20_000).ok_or_else(|| TestCaseError::fail("steps"))?;
    let relaxed = relaxation::equilibrium(&network, &members, tolerance, steps).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    for (p_fdm, p_dr) in fdm.positions.iter().zip(&relaxed.positions) {
        prop_assert!((p_fdm - p_dr).norm() < 1e-6, "positions match: fdm={p_fdm:?} dr={p_dr:?}");
    }
    for (f_fdm, f_dr) in fdm.forces.iter().zip(relaxed.forces.iter()) {
        prop_assert!((f_fdm - f_dr).abs() < 1e-5, "forces match: fdm={f_fdm} dr={f_dr}");
    }
    Ok(())
}
