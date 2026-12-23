use core::assert_matches;
use core::num::NonZero;
use core::range::RangeInclusive;

use bounded_integer::BoundedU32;
use nalgebra::{Isometry3, Point3, Vector3, matrix};
use nlopt::Algorithm;
use nonempty_collections::{NEBTreeMap, NEVec};
use rasm_form_finding::inverse::{Goal, Measure, optima};
use rasm_form_finding::relaxation::{Member, Response};
use rasm_form_finding::{FormError, Input, Network, Node, densities, relaxation};
use rasm_optimization::OptimizeError;
use rasm_optimization::nonlinear::{Optimizer, Settings};
use rasm_stats::Bounds;
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::errors::Failure;
use crate::fixtures::{chain_network, span_network};

// --- [FIXTURES] ------------------------------------------------------------------------

const COINCIDENT_FREE: Node = Node::Free { position: Point3::new(0.0, 0.0, 0.0), load: Vector3::new(0.0, 0.0, 0.0) };
const COINCIDENT_SUPPORT: Node = Node::Support(Point3::new(0.0, 0.0, 0.0));
const RELAXATION_TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-6);

fn bounded_span() -> Result<(Network, NEBTreeMap<&'static str, Bounds>, Settings<'static>), Failure> {
    let network = loaded_span()?;
    let space = NEBTreeMap::new("group", Bounds::try_new(RangeInclusive { start: 0.1, last: 10.0 })?);
    let settings = Settings { optimizer: Optimizer { algorithm: Algorithm::Lbfgs, maxeval: BoundedU32::const_new::<100>(), .. }, seed: 0, .. };
    Ok((network, space, settings))
}

fn loaded_span() -> Result<Network, NEVec<FormError>> { span_network(Point3::origin(), Vector3::new(0.0, 0.0, -2.0)) }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [NETWORKS]

#[rstest]
#[case::inf_free_position(Node::Free { position: Point3::new(0.0, f64::INFINITY, 0.0), load: Vector3::zeros() })]
#[case::infinite_free_load(Node::Free { position: Point3::new(1.0, 0.0, 0.0), load: Vector3::new(0.0, 0.0, f64::NEG_INFINITY) })]
fn network_refuses_invalid_free_node(#[case] node: Node) {
    let result = chain_network([COINCIDENT_SUPPORT, node]);
    assert_matches!(result.as_ref().map_err(|errors| errors.iter().as_slice()), Err([FormError::Entry { input: Input::Nodes, index: 1 }]));
}

#[test]
fn network_accumulates_node_and_edge_errors() {
    let result = Network::new(vec![Node::Support(Point3::new(f64::NAN, 0.0, 0.0)), Node::Free { position: Point3::origin(), load: Vector3::zeros() }], vec![[0, 0], [0, 5]]);
    assert_matches!(
        result.as_ref().map_err(|errors| errors.iter().as_slice()),
        Err([FormError::Entry { input: Input::Nodes, index: 0 }, FormError::Entry { input: Input::Edges, index: 0 }, FormError::Entry { input: Input::Edges, index: 1 }])
    );
}

#[rstest]
#[case::disconnected(
    vec![COINCIDENT_SUPPORT, COINCIDENT_FREE, COINCIDENT_FREE, COINCIDENT_FREE],
    vec![[0, 1], [2, 3]], vec![2, 3],
)]
#[case::isolated_free(
    vec![COINCIDENT_SUPPORT, COINCIDENT_FREE],
    vec![], vec![1],
)]
#[case::no_supports(
    vec![COINCIDENT_FREE; 2],
    vec![[0, 1]], vec![0, 1],
)]
fn network_refuses_every_ungrounded_node(#[case] nodes: Vec<Node>, #[case] edges: Vec<[usize; 2]>, #[case] expected: Vec<usize>) {
    let result = Network::new(nodes, edges);
    assert_matches!(&result, Err(found) if found.iter().eq_by(&expected, |error, expected| matches!(error, FormError::Floating { node } if node == expected)));
}

// --- [DENSITIES]

#[rstest]
#[case::short(&[1.0])]
#[case::long(&[1.0, 2.0, 3.0])]
fn densities_refuses_wrong_shape(#[case] values: &[f64]) -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let result = densities::equilibrium(&network, values.into());
    assert_matches!(result.as_ref().map_err(|errors| errors.iter().as_slice()), Err([FormError::Shape { input: Input::Densities, expected: 2, found }]) if *found == values.len());
    Ok(())
}

#[rstest]
#[case::nan(f64::NAN)]
#[case::infinite(f64::INFINITY)]
fn densities_refuses_nonfinite_entry(#[case] value: f64) -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let result = densities::equilibrium(&network, [1.0, value].as_slice().into());
    assert_matches!(result.as_ref().map_err(|errors| errors.iter().as_slice()), Err([FormError::Entry { input: Input::Densities, index: 1 }]));
    Ok(())
}

#[test]
fn densities_accumulates_shape_and_entry_errors() -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let result = densities::equilibrium(&network, [f64::INFINITY].as_slice().into());
    assert_matches!(
        result.as_ref().map_err(|errors| errors.iter().as_slice()),
        Err([FormError::Shape { input: Input::Densities, expected: 2, found: 1 }, FormError::Entry { input: Input::Densities, index: 0 }])
    );
    Ok(())
}

#[test]
fn densities_refuses_singular_laplacian() -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let result = densities::equilibrium(&network, [3.0, -3.0].as_slice().into());
    assert_matches!(result.as_ref().map_err(|errors| errors.iter().as_slice()), Err([FormError::Singular]));
    Ok(())
}

// --- [RELAXATION]

#[rstest]
#[case::zero_stiffness(0.0, 0.0)]
#[case::negative_stiffness(-1.0, 0.0)]
#[case::infinite_stiffness(f64::INFINITY, 0.0)]
#[case::nan_stiffness(f64::NAN, 0.0)]
#[case::negative_rest(1.0, -0.1)]
#[case::nan_rest(1.0, f64::NAN)]
#[case::infinite_rest(1.0, f64::INFINITY)]
fn relaxation_refuses_invalid_member(#[case] stiffness: f64, #[case] rest: f64) -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let members = [Member { stiffness: 1.0, rest: 0.0, response: Response::Bar }, Member { stiffness, rest, response: Response::Bar }];
    let result = relaxation::equilibrium(&network, &members, RELAXATION_TOLERANCE, const { NonZero::new(50).unwrap() });
    assert_matches!(result.as_ref().map_err(|errors| errors.iter().as_slice()), Err([FormError::Entry { input: Input::Members, index: 1 }]));
    Ok(())
}

#[test]
fn relaxation_accumulates_shape_and_member_entry_errors() -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let result = relaxation::equilibrium(&network, &[Member { stiffness: 0.0, rest: 0.0, response: Response::Bar }], RELAXATION_TOLERANCE, const { NonZero::new(50).unwrap() });
    assert_matches!(
        result.as_ref().map_err(|errors| errors.iter().as_slice()),
        Err([FormError::Shape { input: Input::Members, expected: 2, found: 1 }, FormError::Entry { input: Input::Members, index: 0 }])
    );
    Ok(())
}

#[rstest]
#[case::bar_diverges(Response::Bar)]
#[case::strut_diverges(Response::Strut)]
fn relaxation_coincident_bar_or_strut_with_positive_rest_diverges(#[case] response: Response) -> Result<(), NEVec<FormError>> {
    let network = chain_network([COINCIDENT_SUPPORT, COINCIDENT_FREE])?;
    let members = [Member { stiffness: 5.0, rest: 1.0, response }];
    let found = relaxation::equilibrium(&network, &members, RELAXATION_TOLERANCE, const { NonZero::new(10).unwrap() });
    assert_matches!(&found, Err(list) if matches!(list.first(), FormError::Diverged { step: 0 }));
    Ok(())
}

#[test]
fn relaxation_coincident_cable_with_positive_rest_clamps_slack() -> Result<(), NEVec<FormError>> {
    let network = chain_network([COINCIDENT_SUPPORT, COINCIDENT_FREE])?;
    let members = [Member { stiffness: 5.0, rest: 1.0, response: Response::Cable }];
    let form = relaxation::equilibrium(&network, &members, RELAXATION_TOLERANCE, const { NonZero::new(10).unwrap() })?;
    assert_eq!(form.forces[0], 0.0, "slack cable produces zero force");
    Ok(())
}

#[rstest]
#[case::coincident_bar(0.0, Member { stiffness: 5.0, rest: 1.0, response: Response::Bar })]
#[case::coincident_strut(0.0, Member { stiffness: 5.0, rest: 1.0, response: Response::Strut })]
#[case::overflowing_force(1.0e308, Member { stiffness: 2.0, rest: 0.0, response: Response::Bar })]
fn relaxation_rejects_undefined_supported_member_force(#[case] end_x: f64, #[case] member: Member) -> Result<(), NEVec<FormError>> {
    let network = chain_network([COINCIDENT_SUPPORT, Node::Support(Point3::new(end_x, 0.0, 0.0))])?;
    let result = relaxation::equilibrium(&network, &[member], RELAXATION_TOLERANCE, const { NonZero::new(10).unwrap() });
    assert_matches!(result.as_ref().map_err(|errors| errors.iter().as_slice()), Err([FormError::Diverged { step: 0 }]));
    Ok(())
}

#[rstest]
#[case::zero_rest_strut(2.0, Response::Strut, as_const!(StrictlyPositiveFinite, 1.0e-9), const { NonZero::new(5).unwrap() }, 2.0)]
#[case::bar_after_one_step(1.0, Response::Bar, as_const!(StrictlyPositiveFinite, 1.0e-12), NonZero::<u32>::MIN, 1.5)]
fn relaxation_reports_residual_at_step_limit(
    #[case] stiffness: f64,
    #[case] response: Response,
    #[case] tolerance: StrictlyPositiveFinite,
    #[case] steps: NonZero<u32>,
    #[case] expected: f64,
) -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let result = relaxation::equilibrium(&network, &[Member { stiffness, rest: 0.0, response }; 2], tolerance, steps);
    assert_matches!(
        result.as_ref().map_err(|errors| errors.iter().as_slice()),
        Err([FormError::Unconverged { steps: actual, residual }]) if *actual == steps && (*residual - expected).abs() < 1e-12
    );
    Ok(())
}

// --- [OPTIMIZATION]

#[rstest]
#[case::unknown_position(1.0, Measure::Position { node: 3, target: Point3::origin() })]
#[case::nonfinite_position_target(1.0, Measure::Position { node: 1, target: Point3::new(f64::INFINITY, 0.0, 0.0) })]
#[case::fixed_plane(1.0, Measure::Plane { node: 0, plane: Isometry3::identity() })]
#[case::unknown_length_edge(1.0, Measure::Length { edge: 2, target: 1.0 })]
#[case::nonfinite_length(1.0, Measure::Length { edge: 0, target: f64::INFINITY })]
#[case::nonfinite_force(1.0, Measure::Force { edge: 0, target: f64::NAN })]
#[case::negative_weight(-1.0, Measure::Force { edge: 0, target: -1.0 })]
#[case::nonfinite_weight(f64::INFINITY, Measure::Length { edge: 0, target: 1.0 })]
fn optima_refuses_invalid_goal_entry(#[case] weight: f64, #[case] measure: Measure) -> Result<(), Failure> {
    let (network, space, settings) = bounded_span()?;
    let goals = [Goal { weight: 1.0, measure: Measure::Force { edge: 0, target: -1.0 } }, Goal { weight, measure }];
    let result = optima(&network, &goals, &space, &["group"; 2], matrix![1.0].as_view(), &settings);
    assert_matches!(result.as_ref().map_err(|errors| errors.iter().as_slice()), Err([FormError::Entry { input: Input::Goals, index: 1 }]));
    Ok(())
}

#[test]
fn optima_refuses_bad_groups_and_invalid_goals_together() -> Result<(), Failure> {
    let (network, space, settings) = bounded_span()?;
    let bad_goals = [
        Goal { weight: 1.0, measure: Measure::Position { node: 0, target: Point3::origin() } },
        Goal { weight: 0.0, measure: Measure::Position { node: 1, target: Point3::origin() } },
        Goal { weight: 1.0, measure: Measure::Length { edge: 0, target: -1.0 } },
        Goal { weight: 1.0, measure: Measure::Force { edge: 9, target: 1.0 } },
        Goal { weight: 1.0, measure: Measure::Plane { node: 1, plane: Isometry3::translation(f64::NAN, 0.0, 0.0) } },
    ];
    let result = optima(&network, &bad_goals, &space, &["missing"], matrix![1.0].as_view(), &settings);
    assert_matches!(
        result.as_ref().map_err(|errors| errors.iter().as_slice()),
        Err([
            FormError::Shape { input: Input::Groups, expected: 2, found: 1 },
            FormError::Entry { input: Input::Groups, index: 0 },
            FormError::Entry { input: Input::Goals, index: 0 },
            FormError::Entry { input: Input::Goals, index: 1 },
            FormError::Entry { input: Input::Goals, index: 2 },
            FormError::Entry { input: Input::Goals, index: 3 },
            FormError::Entry { input: Input::Goals, index: 4 },
        ])
    );
    Ok(())
}

#[test]
fn optima_reports_invalid_start_in_its_column_without_discarding_other_columns() -> Result<(), Failure> {
    let (network, space, settings) = bounded_span()?;
    let goals = [Goal { weight: 1.0, measure: Measure::Position { node: 1, target: Point3::new(0.0, 0.0, -0.5) } }];
    let [bad, good] = Failure::start_outcomes(optima(&network, &goals, &space, &["group"; 2], matrix![0.0, 1.0].as_view(), &settings)?)?;
    assert_matches!(bad.as_ref().map_err(|errors| errors.iter().as_slice()), Err([FormError::Optimize(OptimizeError::Entry { input: rasm_optimization::Input::Start, index: 0 })]));
    approx::assert_abs_diff_eq!(good?.solution.point[0], 2.0, epsilon = 1.0e-6);
    Ok(())
}
