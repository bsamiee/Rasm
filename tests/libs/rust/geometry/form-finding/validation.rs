use core::assert_matches;
use core::num::NonZero;
use core::range::RangeInclusive;

use bounded_integer::BoundedU32;
use nalgebra::{DMatrixView, DVectorView, Isometry3, Point3, Vector3};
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
use crate::{chain_network, span_network};

// --- [CONSTANTS] -----------------------------------------------------------------------

const RELAXATION_TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-6);
const COINCIDENT_SUPPORT: Node = Node::Support(Point3::new(0.0, 0.0, 0.0));
const COINCIDENT_FREE: Node = Node::Free { position: Point3::new(0.0, 0.0, 0.0), load: Vector3::new(0.0, 0.0, 0.0) };

// --- [OPERATIONS] ----------------------------------------------------------------------

fn loaded_span() -> Result<Network, NEVec<FormError>> { span_network(Point3::origin(), Vector3::new(0.0, 0.0, -2.0)) }

fn bounded_span() -> Result<(Network, NEBTreeMap<&'static str, Bounds>, Settings<'static>), Failure> {
    let network = loaded_span()?;
    let space = NEBTreeMap::new("group", Bounds::try_new(RangeInclusive { start: 0.1, last: 10.0 })?);
    let settings = Settings { optimizer: Optimizer { algorithm: Algorithm::Lbfgs, maxeval: BoundedU32::const_new::<100>(), .. }, seed: 0, .. };
    Ok((network, space, settings))
}

#[rstest]
#[case::inf_free_position(
    vec![Node::Support(Point3::origin()), Node::Free { position: Point3::new(0.0, f64::INFINITY, 0.0), load: Vector3::zeros() }],
    vec![[0, 1]],
    Input::Nodes,
    1,
)]
#[case::nan_free_load(
    vec![Node::Support(Point3::origin()), Node::Free { position: Point3::new(1.0, 0.0, 0.0), load: Vector3::new(0.0, 0.0, f64::NEG_INFINITY) }],
    vec![[0, 1]],
    Input::Nodes,
    1,
)]
fn network_refuses_invalid_node_or_edge_entry(#[case] nodes: Vec<Node>, #[case] edges: Vec<[usize; 2]>, #[case] input: Input, #[case] index: usize) {
    let found = Network::new(nodes, edges).err().map(Vec::from);
    assert_matches!(found.as_deref(), Some([FormError::Entry { input: got_input, index: got_index }]) if *got_input == input && *got_index == index);
}

#[test]
fn network_accumulates_node_and_edge_errors() {
    let result = Network::new(vec![Node::Support(Point3::new(f64::NAN, 0.0, 0.0)), Node::Free { position: Point3::origin(), load: Vector3::zeros() }], vec![[0, 0], [0, 5]]);
    let found = result.err().map(Vec::from);
    assert_matches!(
        found.as_deref(),
        Some([FormError::Entry { input: Input::Nodes, index: 0 }, FormError::Entry { input: Input::Edges, index: 0 }, FormError::Entry { input: Input::Edges, index: 1 }])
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

#[rstest]
#[case::short(&[1.0])]
#[case::long(&[1.0, 2.0, 3.0])]
fn densities_refuses_wrong_shape(#[case] values: &[f64]) -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let found = densities::equilibrium(&network, DVectorView::from_slice(values, values.len())).err().map(Vec::from);
    assert_matches!(found.as_deref(), Some([FormError::Shape { input: Input::Densities, expected: 2, found }]) if *found == values.len());
    Ok(())
}

#[rstest]
#[case::nan(f64::NAN)]
#[case::infinite(f64::INFINITY)]
fn densities_refuses_nonfinite_entry(#[case] value: f64) -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let found = densities::equilibrium(&network, DVectorView::from_slice(&[1.0, value], 2)).err().map(Vec::from);
    assert_matches!(found.as_deref(), Some([FormError::Entry { input: Input::Densities, index: 1 }]));
    Ok(())
}

#[test]
fn densities_accumulates_shape_and_entry_errors() -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let found = densities::equilibrium(&network, DVectorView::from_slice(&[f64::INFINITY], 1)).err().map(Vec::from);
    assert_matches!(found.as_deref(), Some([FormError::Shape { input: Input::Densities, expected: 2, found: 1 }, FormError::Entry { input: Input::Densities, index: 0 }]));
    Ok(())
}

#[test]
fn densities_refuses_singular_laplacian() -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let found = densities::equilibrium(&network, DVectorView::from_slice(&[3.0, -3.0], 2)).err().map(Vec::from);
    assert_matches!(found.as_deref(), Some([FormError::Singular]));
    Ok(())
}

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
    let found = result.err().map(Vec::from);
    assert_matches!(found.as_deref(), Some([FormError::Entry { input: Input::Members, index: 1 }]));
    Ok(())
}

#[test]
fn relaxation_accumulates_shape_and_member_entry_errors() -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let result = relaxation::equilibrium(&network, &[Member { stiffness: 0.0, rest: 0.0, response: Response::Bar }], RELAXATION_TOLERANCE, const { NonZero::new(50).unwrap() });
    let found = result.err().map(Vec::from);
    assert_matches!(found.as_deref(), Some([FormError::Shape { input: Input::Members, expected: 2, found: 1 }, FormError::Entry { input: Input::Members, index: 0 }]));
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

#[rstest]
#[case::bar(Response::Bar)]
#[case::strut(Response::Strut)]
fn relaxation_coincident_supported_members_with_positive_rest_diverge(#[case] response: Response) -> Result<(), NEVec<FormError>> {
    let network = chain_network([COINCIDENT_SUPPORT; 2])?;
    let members = [Member { stiffness: 5.0, rest: 1.0, response }];
    let result = relaxation::equilibrium(&network, &members, RELAXATION_TOLERANCE, const { NonZero::new(10).unwrap() });
    let found = result.err().map(Vec::from);
    assert_matches!(found.as_deref(), Some([FormError::Diverged { step: 0 }]));
    Ok(())
}

#[test]
fn relaxation_rejects_overflowing_supported_edge_force() -> Result<(), NEVec<FormError>> {
    let network = chain_network([COINCIDENT_SUPPORT, Node::Support(Point3::new(1.0e308, 0.0, 0.0))])?;
    let members = [Member { stiffness: 2.0, rest: 0.0, response: Response::Bar }];
    let result = relaxation::equilibrium(&network, &members, RELAXATION_TOLERANCE, const { NonZero::new(10).unwrap() });
    let found = result.err().map(Vec::from);
    assert_matches!(found.as_deref(), Some([FormError::Diverged { step: 0 }]));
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

#[test]
fn relaxation_reports_unconverged_when_strut_has_zero_rest() -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-9);
    let steps = const { NonZero::new(5).unwrap() };
    let zero_rest_struts = [Member { stiffness: 2.0, rest: 0.0, response: Response::Strut }; 2];
    let found = relaxation::equilibrium(&network, &zero_rest_struts, tolerance, steps).err().map(Vec::from);
    assert_matches!(found.as_deref(), Some([FormError::Unconverged { steps: actual, residual }]) if *actual == steps && (*residual - 2.0).abs() < 1e-12);
    Ok(())
}

#[test]
fn relaxation_reports_remaining_force_after_one_step() -> Result<(), NEVec<FormError>> {
    let network = loaded_span()?;
    let members = [Member { stiffness: 1.0, rest: 0.0, response: Response::Bar }; 2];
    let steps = NonZero::<u32>::MIN;
    let result = relaxation::equilibrium(&network, &members, as_const!(StrictlyPositiveFinite, 1.0e-12), steps);
    let found = result.err().map(Vec::from);
    assert_matches!(found.as_deref(), Some([FormError::Unconverged { steps: actual, residual }]) if *actual == steps && (*residual - 1.5).abs() < 1e-12);
    Ok(())
}

#[test]
fn optima_refuses_bad_groups_and_invalid_goals_together() -> Result<(), Failure> {
    let (network, space, settings) = bounded_span()?;
    let starts = DMatrixView::from_slice(&[1.0], 1, 1);
    let bad_goals = [
        Goal { weight: 1.0, measure: Measure::Position { node: 0, target: Point3::origin() } },
        Goal { weight: 0.0, measure: Measure::Position { node: 1, target: Point3::origin() } },
        Goal { weight: 1.0, measure: Measure::Length { edge: 0, target: -1.0 } },
        Goal { weight: 1.0, measure: Measure::Force { edge: 9, target: 1.0 } },
        Goal { weight: 1.0, measure: Measure::Plane { node: 1, plane: Isometry3::translation(f64::NAN, 0.0, 0.0) } },
    ];
    let result = optima(&network, &bad_goals, &space, &["missing"], starts, &settings);
    let found = result.err().map(Vec::from);
    assert_matches!(
        found.as_deref(),
        Some([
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
    let starts = DMatrixView::from_slice(&[1.0], 1, 1);
    let found = optima(&network, &goals, &space, &["group"; 2], starts, &settings).err().map(Vec::from);
    assert_matches!(found.as_deref(), Some([FormError::Entry { input: Input::Goals, index: 1 }]));
    Ok(())
}

#[test]
fn optima_reports_invalid_start_in_its_column_without_discarding_other_columns() -> Result<(), Failure> {
    let (network, space, settings) = bounded_span()?;
    let goals = [Goal { weight: 1.0, measure: Measure::Position { node: 1, target: Point3::new(0.0, 0.0, -0.5) } }];
    let starts = DMatrixView::from_slice(&[0.0, 1.0], 1, 2);
    let [bad, good]: [_; 2] = optima(&network, &goals, &space, &["group"; 2], starts, &settings)?.try_into().map_err(|found: Vec<_>| Failure::Optima { expected: 2, found: found.len() })?;
    let bad = bad.err().map(Vec::from);
    assert_matches!(bad.as_deref(), Some([FormError::Optimize(OptimizeError::Entry { input: rasm_optimization::Input::Start, index: 0 })]));
    approx::assert_abs_diff_eq!(good?.solution.point[0], 2.0, epsilon = 1.0e-6);
    Ok(())
}
