use core::iter;
use core::num::NonZero;

use approx::assert_abs_diff_eq;
use nalgebra::{DVector, Point3, Vector3};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_form_finding::relaxation::{Member, Response};
use rasm_form_finding::{Network, Node, densities, relaxation};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Failure, GroundedNet, grounded_network};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::hanging_tension(10.0, 2.0, -5.0, -2.5)]
#[case::compressed_bar(10.0, 2.0, 5.0, -1.5)]
fn vertical_spring_bar_matches_hookes_law(#[case] stiffness: f64, #[case] rest: f64, #[case] load_z: f64, #[case] expected_z: f64) -> Result<(), Failure> {
    let network = Network::new(vec![Node::Support(Point3::origin()), Node::Free { position: Point3::new(0.0, 0.0, -1.8), load: Vector3::new(0.0, 0.0, load_z) }], vec![[0, 1]])?;
    let members = [Member { stiffness, rest, response: Response::Bar }];
    let form = relaxation::equilibrium(&network, &members, as_const!(StrictlyPositiveFinite, 1.0e-10), const { NonZero::new(5_000).unwrap() })?;
    assert_abs_diff_eq!(form.positions[1].z, expected_z, epsilon = 1.0e-8);
    assert_abs_diff_eq!(form.forces[0], -load_z, epsilon = 1.0e-8);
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
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-9);
    let steps = const { NonZero::new(5_000).unwrap() };
    let members = [
        Member { stiffness: 10.0, rest: 3.0, response: Response::Cable },
        Member { stiffness: 10.0, rest: 3.0, response: Response::Cable },
        Member { stiffness: 10.0, rest: 2.5, response: Response::Strut },
    ];
    let form = relaxation::equilibrium(&network, &members, tolerance, steps)?;
    assert_abs_diff_eq!(form.forces[0], 0.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(form.forces[1], 0.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(form.forces[2], -1.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(form.positions[1].z, 0.4, epsilon = 1.0e-8);
    Ok(())
}

#[rstest]
#[case::active_cable(Response::Cable, 0.5, -2.0, 1.0)]
#[case::slack_strut(Response::Strut, 0.5, -3.0, 0.0)]
#[case::zero_rest_strut(Response::Strut, 0.0, -3.0, 0.0)]
fn unilateral_members_obey_their_tension_domain(#[case] response: Response, #[case] rest: f64, #[case] load: f64, #[case] expected_force: f64) -> Result<(), Failure> {
    let network = Network::new(
        vec![Node::Support(Point3::origin()), Node::Free { position: Point3::new(0.8, 0.0, 0.0), load: Vector3::new(load, 0.0, 0.0) }, Node::Support(Point3::new(4.0, 0.0, 0.0))],
        vec![[0, 1], [1, 2]],
    )?;
    let members = [Member { stiffness: 2.0, rest, response }, Member { stiffness: 1.0, rest: 0.0, response: Response::Bar }];
    let form = relaxation::equilibrium(&network, &members, as_const!(StrictlyPositiveFinite, 1.0e-10), const { NonZero::new(5_000).unwrap() })?;
    assert_abs_diff_eq!(form.positions[1].x, 1.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(form.forces.as_slice(), [expected_force, 3.0].as_slice(), epsilon = 1.0e-8);
    Ok(())
}

#[test]
fn nonlinear_two_bar_arch_matches_independent_newton_root() -> Result<(), Failure> {
    let (stiffness, rest, load) = (15.0_f64, 1.4_f64, 1.2_f64);
    let network = Network::new(
        vec![Node::Support(Point3::new(-1.0, 0.0, 0.0)), Node::Free { position: Point3::new(0.0, 0.0, 0.8), load: Vector3::new(0.0, 0.0, -load) }, Node::Support(Point3::new(1.0, 0.0, 0.0))],
        vec![[0, 1], [1, 2]],
    )?;
    let members = [Member { stiffness, rest, response: Response::Bar }, Member { stiffness, rest, response: Response::Bar }];
    let form = relaxation::equilibrium(&network, &members, as_const!(StrictlyPositiveFinite, 1.0e-11), const { NonZero::new(10_000).unwrap() })?;
    let expected_z = (0..30).fold(0.8_f64, |height, _| {
        let len = 1.0_f64.hypot(height);
        let residual = (2.0 * stiffness * (1.0 - rest / len)).mul_add(height, load);
        let slope = 2.0 * stiffness * (1.0 - rest / (len * len * len));
        height - residual / slope
    });
    assert_abs_diff_eq!(form.positions[1].z, expected_z, epsilon = 1.0e-9);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(48))]
fn zero_rest_bar_relaxation_matches_force_density_method(#[strategy = grounded_network()] net: GroundedNet) -> Result<(), TestCaseError> {
    let network = Network::new(net.nodes, net.edges).map_err(Failure::from)?;
    let values = DVector::from_vec(net.densities.clone());
    let fdm = densities::equilibrium(&network, values.as_view()).map_err(Failure::from)?;
    let members: Vec<Member> = net.densities.into_iter().map(|stiffness| Member { stiffness, rest: 0.0, response: Response::Bar }).collect();
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-9);
    let steps = const { NonZero::new(20_000).unwrap() };
    let relaxed = relaxation::equilibrium(&network, &members, tolerance, steps).map_err(Failure::from)?;
    prop_assert_eq!(fdm.positions.len(), relaxed.positions.len());
    prop_assert_eq!(fdm.reactions.len(), relaxed.reactions.len());
    prop_assert_eq!(fdm.forces.len(), relaxed.forces.len());
    prop_assert_eq!(fdm.lengths.len(), relaxed.lengths.len());
    iter::zip(&fdm.positions, &relaxed.positions).try_for_each(|(p_fdm, p_dr)| {
        prop_assert!((p_fdm - p_dr).norm() < 1.0e-6, "positions match: fdm={p_fdm:?} dr={p_dr:?}");
        Ok::<(), TestCaseError>(())
    })?;
    iter::zip(fdm.forces.iter(), relaxed.forces.iter()).try_for_each(|(f_fdm, f_dr)| {
        prop_assert!((f_fdm - f_dr).abs() < 1.0e-5, "forces match: fdm={f_fdm} dr={f_dr}");
        Ok::<(), TestCaseError>(())
    })?;
    iter::zip(fdm.lengths.iter(), relaxed.lengths.iter()).try_for_each(|(length_fdm, length_dr)| {
        prop_assert!((length_fdm - length_dr).abs() < 1.0e-7, "lengths match: fdm={length_fdm} dr={length_dr}");
        Ok::<(), TestCaseError>(())
    })?;
    iter::zip(&fdm.reactions, &relaxed.reactions).try_for_each(|(reaction_fdm, reaction_dr)| {
        prop_assert!((reaction_fdm - reaction_dr).norm() < 1.0e-7, "reactions match: fdm={reaction_fdm:?} dr={reaction_dr:?}");
        Ok(())
    })
}
