use core::iter;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU32;
use nalgebra::{DMatrixView, Isometry3, Point3, UnitQuaternion, Vector2, Vector3};
use nlopt::Algorithm;
use nonempty_collections::{NEBTreeMap, nebtm};
use rasm_form_finding::inverse::{Goal, Measure, optima};
use rasm_form_finding::{Network, Node};
use rasm_optimization::nonlinear::{Optimizer, Settings};
use rasm_stats::Bounds;
use rstest::rstest;
use typed_floats::as_const;

use crate::errors::Failure;
use crate::star_network;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LBFGS: Settings<'static> = Settings {
    optimizer: Optimizer {
        algorithm: Algorithm::Lbfgs,
        maxeval: BoundedU32::const_new::<400>(),
        ftol_abs: Some(as_const!(StrictlyPositiveFinite, 1.0e-14)),
        xtol_rel: Some(as_const!(StrictlyPositiveFinite, 1.0e-12)),
        ..
    },
    seed: 7,
    ..
};
const TENT_SUPPORTS: [Point3<f64>; 4] = [Point3::new(-1.0, -1.0, 0.0), Point3::new(1.0, -1.0, 0.0), Point3::new(1.0, 1.0, 0.0), Point3::new(-1.0, 1.0, 0.0)];
const TENT_LOAD: Vector3<f64> = Vector3::new(0.4, -0.2, -3.0);
const UNIFORM_TENT_CENTER: Point3<f64> = Point3::new(0.05, -0.025, -0.375);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn reference_geometry(left: f64, right: f64) -> (Point3<f64>, [f64; 4], [f64; 4]) {
    let weights = [left, right, right, left];
    let weighted_supports = iter::zip(TENT_SUPPORTS, weights).map(|(support, weight)| support.coords * weight).sum::<Vector3<f64>>();
    let center = Point3::from((weighted_supports + TENT_LOAD) / weights.into_iter().sum::<f64>());
    let lengths = TENT_SUPPORTS.map(|support| (center - support).norm());
    let forces = core::array::from_fn(|index| weights[index] * lengths[index]);
    (center, lengths, forces)
}

fn reference_cost(densities: Vector2<f64>, goals: &[Goal]) -> f64 {
    let (center, lengths, forces) = reference_geometry(densities.x, densities.y);
    goals
        .iter()
        .map(|goal| {
            let squared = match goal.measure {
                Measure::Position { target, .. } => (center - target).norm_squared(),
                Measure::Plane { plane, .. } => (center.coords - plane.translation.vector).dot(&(plane.rotation * Vector3::z())).powi(2),
                Measure::Length { edge, target } => (lengths[edge] - target).powi(2),
                Measure::Force { edge, target } => (forces[edge] - target).powi(2),
            };
            goal.weight * squared
        })
        .sum()
}

fn directional_derivative(densities: Vector2<f64>, direction: Vector2<f64>, goals: &[Goal]) -> f64 {
    let step = 1.0e-6;
    let delta = direction * step;
    (reference_cost(densities + delta, goals) - reference_cost(densities - delta, goals)) / (2.0 * step)
}

fn inclined_plane(center: Point3<f64>, offset: f64) -> Isometry3<f64> {
    let rotation = UnitQuaternion::from_axis_angle(&Vector3::y_axis(), 0.4);
    let translation = center.coords + rotation * Vector3::z() * offset;
    Isometry3::from_parts(translation.into(), rotation)
}

#[rstest]
#[case::position(|offset| Measure::Position { node: TENT_SUPPORTS.len(), target: UNIFORM_TENT_CENTER + Vector3::new(1.0, 0.5, 2.0) * offset }, 0.315)]
#[case::plane(|offset| Measure::Plane { node: TENT_SUPPORTS.len(), plane: inclined_plane(UNIFORM_TENT_CENTER, offset) }, 0.06)]
#[case::length(|offset| Measure::Length { edge: 0, target: 2.19375_f64.sqrt() + offset }, 0.06)]
#[case::force(|offset| Measure::Force { edge: 0, target: 2.0_f64.mul_add(2.19375_f64.sqrt(), 2.0 * offset) }, 0.24)]
fn every_measure_recovers_known_density_and_is_stationary_at_nonzero_residual(#[case] measure: fn(f64) -> Measure, #[case] expected_cost: f64) -> Result<(), Failure> {
    let goals = [(2.0, -0.1), (1.0, 0.2)].map(|(weight, offset)| Goal { weight, measure: measure(offset) });
    let network = star_network(TENT_SUPPORTS, TENT_LOAD)?;
    let bounds = Bounds::try_new(RangeInclusive { start: 0.5, last: 8.0 })?;
    let space = NEBTreeMap::new("all", bounds);
    let starts = DMatrixView::from_slice(&[1.0, 4.5], 1, 2);
    let outcomes = optima(&network, &goals, &space, &["all"; TENT_SUPPORTS.len()], starts, &LBFGS)?;
    assert_eq!(outcomes.len(), 2);
    outcomes.into_iter().try_for_each(|outcome| -> Result<(), Failure> {
        let optimum = outcome?;
        let density = optimum.solution.point[0];
        assert_abs_diff_eq!(density, 2.0, epsilon = 1.0e-6);
        assert_abs_diff_eq!(optimum.solution.objective, expected_cost, epsilon = 1.0e-12);
        let densities = Vector2::repeat(density);
        assert_abs_diff_eq!(reference_cost(densities, &goals), optimum.solution.objective, epsilon = 1.0e-12);
        let slope = directional_derivative(densities, Vector2::repeat(1.0), &goals);
        assert_abs_diff_eq!(slope, 0.0, epsilon = 1.0e-7);
        assert_abs_diff_eq!(optimum.form.positions[TENT_SUPPORTS.len()].coords.as_slice(), UNIFORM_TENT_CENTER.coords.as_slice(), epsilon = 1.0e-6);
        Ok(())
    })
}

#[test]
fn grouped_adjoint_recovers_two_independent_densities_from_mixed_measures() -> Result<(), Failure> {
    let network = star_network(TENT_SUPPORTS, TENT_LOAD)?;
    let (center, lengths, forces) = reference_geometry(2.2, 3.1);
    let goals = [
        Goal { weight: 3.0, measure: Measure::Position { node: TENT_SUPPORTS.len(), target: center } },
        Goal { weight: 2.0, measure: Measure::Plane { node: TENT_SUPPORTS.len(), plane: inclined_plane(center, 0.0) } },
        Goal { weight: 1.5, measure: Measure::Length { edge: 0, target: lengths[0] } },
        Goal { weight: 0.5, measure: Measure::Force { edge: 1, target: forces[1] } },
    ];
    let bounds = Bounds::try_new(RangeInclusive { start: 0.5, last: 8.0 })?;
    let space = nebtm! {"left" => bounds, "right" => bounds};
    let starts = DMatrixView::from_slice(&[1.5, 4.5], 2, 1);
    let [optimum]: [_; 1] =
        optima(&network, &goals, &space, &["left", "right", "right", "left"], starts, &LBFGS)?.try_into().map_err(|found: Vec<_>| Failure::Optima { expected: 1, found: found.len() })?;
    let optimum = optimum?;
    let (left, right) = (optimum.solution.point[0], optimum.solution.point[1]);
    assert_abs_diff_eq!(left, 2.2, epsilon = 1.0e-6);
    assert_abs_diff_eq!(right, 3.1, epsilon = 1.0e-6);
    assert_abs_diff_eq!(optimum.solution.objective, 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(optimum.form.positions[TENT_SUPPORTS.len()].coords.as_slice(), center.coords.as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(optimum.form.lengths.as_slice(), lengths.as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(optimum.form.forces.as_slice(), forces.as_slice(), epsilon = 1.0e-6);
    let densities = Vector2::new(left, right);
    let left_slope = directional_derivative(densities, Vector2::x(), &goals);
    let right_slope = directional_derivative(densities, Vector2::y(), &goals);
    assert_abs_diff_eq!(left_slope, 0.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(right_slope, 0.0, epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn collapsed_edge_goals_have_zero_directional_derivative() -> Result<(), Failure> {
    let network =
        Network::new(vec![Node::Support(Point3::origin()), Node::Support(Point3::origin()), Node::Free { position: Point3::origin(), load: Vector3::new(0.0, 0.0, -1.0) }], vec![[0, 1], [0, 2]])?;
    let goals = [Goal { weight: 1.0, measure: Measure::Position { node: 2, target: Point3::new(0.0, 0.0, -0.5) } }, Goal { weight: 1.0, measure: Measure::Length { edge: 0, target: 1.0 } }, Goal {
        weight: 1.0,
        measure: Measure::Force { edge: 0, target: 2.0 },
    }];
    let space = NEBTreeMap::new("all", Bounds::try_new(RangeInclusive { start: 0.5, last: 8.0 })?);
    let starts = DMatrixView::from_slice(&[1.0], 1, 1);
    let [optimum]: [_; 1] = optima(&network, &goals, &space, &["all"; 2], starts, &LBFGS)?.try_into().map_err(|found: Vec<_>| Failure::Optima { expected: 1, found: found.len() })?;
    let optimum = optimum?;
    assert_abs_diff_eq!(optimum.solution.point[0], 2.0, epsilon = 1.0e-6);
    assert_abs_diff_eq!(optimum.solution.objective, 5.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(optimum.form.lengths[0], 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(optimum.form.forces[0], 0.0, epsilon = 1.0e-12);
    Ok(())
}
