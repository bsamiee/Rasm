use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU32;
use nalgebra::{DMatrix, Isometry3, Point3, UnitQuaternion, Vector3};
use nlopt::Algorithm;
use nonempty_collections::{NEBTreeMap, nebtm};
use rasm_form_finding::{Goal, Measure, Network, Node, optima};
use rasm_optimization::{Optimizer, Settings};
use rasm_stats::Bounds;
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Failure, Missing};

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

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tent_network() -> Result<Network, Failure> {
    Ok(Network::new(
        vec![
            Node::Support(Point3::new(-1.0, -1.0, 0.0)),
            Node::Support(Point3::new(1.0, -1.0, 0.0)),
            Node::Support(Point3::new(1.0, 1.0, 0.0)),
            Node::Support(Point3::new(-1.0, 1.0, 0.0)),
            Node::Free { position: Point3::origin(), load: Vector3::new(0.4, -0.2, -3.0) },
        ],
        vec![[0, 4], [1, 4], [2, 4], [3, 4]],
    )?)
}

fn reference_geometry(left: f64, right: f64) -> (Point3<f64>, [f64; 4], [f64; 4]) {
    let total = 2.0 * (left + right);
    let center = Point3::new((right - left).mul_add(2.0, 0.4) / total, -0.2 / total, -3.0 / total);
    let lengths = [
        (center.x + 1.0).hypot(center.y + 1.0).hypot(center.z),
        (center.x - 1.0).hypot(center.y + 1.0).hypot(center.z),
        (center.x - 1.0).hypot(center.y - 1.0).hypot(center.z),
        (center.x + 1.0).hypot(center.y - 1.0).hypot(center.z),
    ];
    let forces = [left * lengths[0], right * lengths[1], right * lengths[2], left * lengths[3]];
    (center, lengths, forces)
}

fn reference_cost(left: f64, right: f64, goals: &[Goal]) -> f64 {
    let (center, lengths, forces) = reference_geometry(left, right);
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

fn displaced_plane(offset: f64) -> Isometry3<f64> {
    let rotation = UnitQuaternion::from_axis_angle(&Vector3::y_axis(), 0.4);
    let translation = Vector3::new(0.05, -0.025, -0.375) + rotation * Vector3::z() * offset;
    Isometry3::from_parts(translation.into(), rotation)
}

#[rstest]
#[case::position([
    Goal { weight: 2.0, measure: Measure::Position { node: 4, target: Point3::new(-0.05, -0.075, -0.575) } },
    Goal { weight: 1.0, measure: Measure::Position { node: 4, target: Point3::new(0.25, 0.075, 0.025) } },
], 0.315)]
#[case::plane([
    Goal { weight: 2.0, measure: Measure::Plane { node: 4, plane: displaced_plane(-0.1) } },
    Goal { weight: 1.0, measure: Measure::Plane { node: 4, plane: displaced_plane(0.2) } },
], 0.06)]
#[case::length([
    Goal { weight: 2.0, measure: Measure::Length { edge: 0, target: 2.19375_f64.sqrt() - 0.1 } },
    Goal { weight: 1.0, measure: Measure::Length { edge: 0, target: 2.19375_f64.sqrt() + 0.2 } },
], 0.06)]
#[case::force([
    Goal { weight: 2.0, measure: Measure::Force { edge: 0, target: 2.0_f64.mul_add(2.19375_f64.sqrt(), -0.2) } },
    Goal { weight: 1.0, measure: Measure::Force { edge: 0, target: 2.0_f64.mul_add(2.19375_f64.sqrt(), 0.4) } },
], 0.24)]
fn every_measure_recovers_known_density_and_is_stationary_at_nonzero_residual(#[case] goals: [Goal; 2], #[case] expected_cost: f64) -> Result<(), Failure> {
    let network = tent_network()?;
    let bounds = Bounds::try_new(RangeInclusive { start: 0.5, last: 8.0 })?;
    let space = NEBTreeMap::new("all", bounds);
    let starts = DMatrix::from_row_slice(1, 2, &[1.0, 4.5]);
    let outcomes = optima(&network, &goals, &space, &["all"; 4], starts.as_view(), &LBFGS)?;
    assert_eq!(outcomes.len(), 2);
    outcomes.into_iter().try_for_each(|outcome| -> Result<(), Failure> {
        let optimum = outcome?;
        let density = optimum.solution.point[0];
        assert_abs_diff_eq!(density, 2.0, epsilon = 1.0e-6);
        assert_abs_diff_eq!(optimum.solution.objective, expected_cost, epsilon = 1.0e-12);
        assert_abs_diff_eq!(reference_cost(density, density, &goals), optimum.solution.objective, epsilon = 1.0e-12);
        let step = 1.0e-6;
        let slope = (reference_cost(density + step, density + step, &goals) - reference_cost(density - step, density - step, &goals)) / (2.0 * step);
        assert_abs_diff_eq!(slope, 0.0, epsilon = 1.0e-7);
        let center = Point3::new(0.05, -0.025, -0.375);
        assert_abs_diff_eq!(optimum.form.positions[4].coords.as_slice(), center.coords.as_slice(), epsilon = 1.0e-6);
        Ok(())
    })
}

#[test]
fn grouped_adjoint_recovers_two_independent_densities_from_mixed_measures() -> Result<(), Failure> {
    let network = tent_network()?;
    let (center, lengths, forces) = reference_geometry(2.2, 3.1);
    let plane = Isometry3::from_parts(center.coords.into(), UnitQuaternion::from_axis_angle(&Vector3::y_axis(), 0.4));
    let goals = [
        Goal { weight: 3.0, measure: Measure::Position { node: 4, target: center } },
        Goal { weight: 2.0, measure: Measure::Plane { node: 4, plane } },
        Goal { weight: 1.5, measure: Measure::Length { edge: 0, target: lengths[0] } },
        Goal { weight: 0.5, measure: Measure::Force { edge: 1, target: forces[1] } },
    ];
    let bounds = Bounds::try_new(RangeInclusive { start: 0.5, last: 8.0 })?;
    let space = nebtm! {"left" => bounds, "right" => bounds};
    let starts = DMatrix::from_column_slice(2, 1, &[1.5, 4.5]);
    let optimum = optima(&network, &goals, &space, &["left", "right", "right", "left"], starts.as_view(), &LBFGS)?.into_iter().next().ok_or(Failure::Missing(Missing::GroupedOptimum))??;
    let (left, right) = (optimum.solution.point[0], optimum.solution.point[1]);
    assert_abs_diff_eq!(left, 2.2, epsilon = 1.0e-6);
    assert_abs_diff_eq!(right, 3.1, epsilon = 1.0e-6);
    assert_abs_diff_eq!(optimum.solution.objective, 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(optimum.form.positions[4].coords.as_slice(), center.coords.as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(optimum.form.lengths.as_slice(), lengths.as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(optimum.form.forces.as_slice(), forces.as_slice(), epsilon = 1.0e-6);
    let step = 1.0e-6;
    let left_slope = (reference_cost(left + step, right, &goals) - reference_cost(left - step, right, &goals)) / (2.0 * step);
    let right_slope = (reference_cost(left, right + step, &goals) - reference_cost(left, right - step, &goals)) / (2.0 * step);
    assert_abs_diff_eq!(left_slope, 0.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(right_slope, 0.0, epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn collapsed_edge_goals_have_zero_directional_derivative() -> Result<(), Failure> {
    let network =
        Network::new(vec![Node::Support(Point3::origin()), Node::Support(Point3::origin()), Node::Free { position: Point3::origin(), load: Vector3::new(0.0, 0.0, -1.0) }], vec![[0, 1], [0, 2]])?;
    let goals = [
        Goal { weight: 1.0, measure: Measure::Position { node: 2, target: Point3::new(0.0, 0.0, -0.5) } },
        Goal { weight: 1.0, measure: Measure::Length { edge: 0, target: 1.0 } },
        Goal { weight: 1.0, measure: Measure::Force { edge: 0, target: 2.0 } },
    ];
    let space = NEBTreeMap::new("all", Bounds::try_new(RangeInclusive { start: 0.5, last: 8.0 })?);
    let starts = DMatrix::from_element(1, 1, 1.0);
    let optimum = optima(&network, &goals, &space, &["all"; 2], starts.as_view(), &LBFGS)?.into_iter().next().ok_or(Failure::Missing(Missing::CollapsedEdgeOptimum))??;
    assert_abs_diff_eq!(optimum.solution.point[0], 2.0, epsilon = 1.0e-6);
    assert_abs_diff_eq!(optimum.solution.objective, 5.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(optimum.form.lengths[0], 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(optimum.form.forces[0], 0.0, epsilon = 1.0e-12);
    Ok(())
}
