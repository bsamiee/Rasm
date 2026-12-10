use core::assert_matches;
use core::num::NonZero;
use core::range::RangeInclusive;

use bounded_integer::BoundedU32;
use nalgebra::{DMatrix, DVector, Isometry3, Point3, Vector3};
use nlopt::Algorithm;
use nonempty_collections::NEBTreeMap;
use rasm_form_finding::relaxation::{Member, Response};
use rasm_form_finding::{FormError, Goal, Input, Measure, Network, Node, densities, optima, relaxation};
use rasm_optimization::{Optimizer, Settings};
use rasm_stats::Bounds;
use rstest::rstest;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn span_network() -> Result<Network, Failure> {
    Ok(Network::new(
        vec![
            Node::Support(Point3::new(-1.0, 0.0, 0.0)),
            Node::Free { position: Point3::new(0.0, 0.0, 0.0), load: Vector3::new(0.0, 0.0, -2.0) },
            Node::Support(Point3::new(1.0, 0.0, 0.0)),
        ],
        vec![[0, 1], [1, 2]],
    )?)
}

#[rstest]
#[case::nan_support(
    vec![Node::Support(Point3::new(f64::NAN, 0.0, 0.0)), Node::Free { position: Point3::origin(), load: Vector3::zeros() }],
    vec![[0, 1]],
    Input::Nodes,
    0,
)]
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
#[case::self_loop_edge(
    vec![Node::Support(Point3::origin()), Node::Free { position: Point3::new(1.0, 0.0, 0.0), load: Vector3::zeros() }],
    vec![[0, 1], [1, 1]],
    Input::Edges,
    1,
)]
#[case::out_of_range_edge(
    vec![Node::Support(Point3::origin()), Node::Free { position: Point3::new(1.0, 0.0, 0.0), load: Vector3::zeros() }],
    vec![[0, 2]],
    Input::Edges,
    0,
)]
fn network_refuses_invalid_node_or_edge_entry(#[case] nodes: Vec<Node>, #[case] edges: Vec<[usize; 2]>, #[case] input: Input, #[case] index: usize) {
    let found = Network::new(nodes, edges).err().map(|list| list.into_iter().collect::<Vec<_>>());
    assert_matches!(found.as_deref(), Some([FormError::Entry { input: got_input, index: got_index }]) if *got_input == input && *got_index == index);
}

#[test]
fn network_accumulates_node_and_edge_errors_and_detects_floating_nodes() {
    let bad = Network::new(
        vec![Node::Support(Point3::new(f64::NAN, 0.0, 0.0)), Node::Free { position: Point3::origin(), load: Vector3::zeros() }],
        vec![[0, 0], [0, 5]],
    );
    assert_eq!(bad.err().map(|list| list.len().get()), Some(3), "accumulates bad node and both bad edges");

    let ungrounded = Network::new(
        vec![
            Node::Support(Point3::origin()),
            Node::Free { position: Point3::new(1.0, 0.0, 0.0), load: Vector3::zeros() },
            Node::Free { position: Point3::new(2.0, 0.0, 0.0), load: Vector3::zeros() },
            Node::Free { position: Point3::new(3.0, 0.0, 0.0), load: Vector3::zeros() },
        ],
        vec![[0, 1], [2, 3]],
    );
    let floating = ungrounded.err().map(|list| {
        list.into_iter()
            .filter_map(|error| match error {
                FormError::Floating { node } => Some(node),
                _ => None,
            })
            .collect::<Vec<_>>()
    });
    assert_eq!(floating, Some(vec![2, 3]), "reports every free node unreachable from any support");

    let no_supports = Network::new(
        vec![
            Node::Free { position: Point3::origin(), load: Vector3::zeros() },
            Node::Free { position: Point3::new(1.0, 0.0, 0.0), load: Vector3::zeros() },
        ],
        vec![[0, 1]],
    );
    assert_eq!(no_supports.err().map(|list| list.len().get()), Some(2));
}

#[rstest]
#[case::wrong_length(vec![1.0], 1)]
#[case::nan_density(vec![1.0, f64::NAN], 1)]
#[case::wrong_length_and_inf(vec![f64::INFINITY], 2)]
fn densities_refuses_bad_shape_and_entries(#[case] values: Vec<f64>, #[case] error_count: usize) -> Result<(), Failure> {
    let network = span_network()?;
    let vector = DVector::from_vec(values);
    let result = densities::equilibrium(&network, vector.as_view());
    assert_eq!(result.err().map(|list| list.len().get()), Some(error_count));
    Ok(())
}

#[test]
fn densities_refuses_singular_laplacian_with_canceling_densities() -> Result<(), Failure> {
    let network = span_network()?;
    let canceling = DVector::from_vec(vec![3.0, -3.0]);
    let found = densities::equilibrium(&network, canceling.as_view()).err().map(|list| list.into_iter().collect::<Vec<_>>());
    assert_matches!(found.as_deref(), Some([FormError::Singular]));
    Ok(())
}

#[rstest]
#[case::zero_stiffness(vec![Member { stiffness: 0.0, rest: 0.0, response: Response::Bar }, Member { stiffness: 1.0, rest: 0.0, response: Response::Bar }])]
#[case::negative_stiffness(vec![Member { stiffness: -1.0, rest: 0.0, response: Response::Bar }, Member { stiffness: 1.0, rest: 0.0, response: Response::Bar }])]
#[case::negative_rest(vec![Member { stiffness: 1.0, rest: -0.1, response: Response::Bar }, Member { stiffness: 1.0, rest: 0.0, response: Response::Bar }])]
#[case::nan_rest(vec![Member { stiffness: 1.0, rest: f64::NAN, response: Response::Bar }, Member { stiffness: 1.0, rest: 0.0, response: Response::Bar }])]
#[case::wrong_member_count(vec![Member { stiffness: 1.0, rest: 0.0, response: Response::Bar }])]
fn relaxation_refuses_invalid_members(#[case] members: Vec<Member>) -> Result<(), Failure> {
    let network = span_network()?;
    let tolerance = StrictlyPositiveFinite::try_from(1e-6)?;
    let steps = NonZero::new(50).ok_or(Failure::Missing("steps"))?;
    let result = relaxation::equilibrium(&network, &members, tolerance, steps);
    assert_matches!(result, Err(_));
    Ok(())
}

#[rstest]
#[case::bar_diverges(Response::Bar)]
#[case::strut_diverges(Response::Strut)]
fn relaxation_coincident_bar_or_strut_with_positive_rest_diverges(#[case] response: Response) -> Result<(), Failure> {
    let network = Network::new(
        vec![Node::Support(Point3::origin()), Node::Free { position: Point3::origin(), load: Vector3::zeros() }],
        vec![[0, 1]],
    )?;
    let members = [Member { stiffness: 5.0, rest: 1.0, response }];
    let found = relaxation::equilibrium(&network, &members, StrictlyPositiveFinite::try_from(1e-6)?, NonZero::new(10).ok_or(Failure::Missing("steps"))?);
    assert_matches!(&found, Err(list) if matches!(list.first(), FormError::Diverged { step: 0 }));
    Ok(())
}

#[test]
fn relaxation_coincident_cable_with_positive_rest_clamps_slack() -> Result<(), Failure> {
    let network = Network::new(
        vec![Node::Support(Point3::origin()), Node::Free { position: Point3::origin(), load: Vector3::zeros() }],
        vec![[0, 1]],
    )?;
    let members = [Member { stiffness: 5.0, rest: 1.0, response: Response::Cable }];
    let form = relaxation::equilibrium(&network, &members, StrictlyPositiveFinite::try_from(1e-6)?, NonZero::new(10).ok_or(Failure::Missing("steps"))?)?;
    assert_eq!(form.forces[0], 0.0, "slack cable produces zero force");
    Ok(())
}

#[test]
fn relaxation_reports_unconverged_when_strut_has_zero_rest_or_steps_too_small() -> Result<(), Failure> {
    let network = span_network()?;
    let tolerance = StrictlyPositiveFinite::try_from(1e-9)?;
    let steps = NonZero::new(5).ok_or(Failure::Missing("steps"))?;
    let zero_rest_struts = [
        Member { stiffness: 2.0, rest: 0.0, response: Response::Strut },
        Member { stiffness: 2.0, rest: 0.0, response: Response::Strut },
    ];
    let found = relaxation::equilibrium(&network, &zero_rest_struts, tolerance, steps).err().map(|list| list.into_iter().collect::<Vec<_>>());
    assert_matches!(found.as_deref(), Some([FormError::Unconverged { residual, .. }]) if (*residual - 2.0).abs() < 1e-12);
    Ok(())
}

#[test]
fn optima_refuses_bad_groups_and_invalid_goals_together() -> Result<(), Failure> {
    let network = span_network()?;
    let space = NEBTreeMap::new("group", Bounds::try_new(RangeInclusive { start: 0.1, last: 10.0 })?);
    let starts = DMatrix::from_element(1, 1, 1.0);
    let settings = Settings {
        optimizer: Optimizer { algorithm: Algorithm::Lbfgs, maxeval: BoundedU32::const_new::<100>(), .. },
        seed: 0,
        ..
    };
    let bad_goals = [
        Goal { weight: 1.0, measure: Measure::Position { node: 0, target: Point3::origin() } },
        Goal { weight: 0.0, measure: Measure::Position { node: 1, target: Point3::origin() } },
        Goal { weight: 1.0, measure: Measure::Length { edge: 0, target: -1.0 } },
        Goal { weight: 1.0, measure: Measure::Force { edge: 9, target: 1.0 } },
        Goal { weight: 1.0, measure: Measure::Plane { node: 1, plane: Isometry3::translation(f64::NAN, 0.0, 0.0) } },
    ];
    let result = optima(&network, &bad_goals, &space, &["missing"], starts.as_view(), &settings);
    assert_eq!(result.err().map(|list| list.len().get()), Some(7), "accumulates group shape, unknown key, and all 5 bad goals");
    Ok(())
}
