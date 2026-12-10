use core::f64::consts::FRAC_PI_4;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU32;
use nalgebra::{DMatrix, DVector, Isometry3, Point3, UnitQuaternion, Vector3};
use nlopt::Algorithm;
use nonempty_collections::NEBTreeMap;
use rasm_form_finding::{Goal, Measure, Network, Node, densities, optima};
use rasm_optimization::{Optimizer, Settings};
use rasm_stats::Bounds;
use rstest::rstest;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::Failure;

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

fn lbfgs_settings() -> Result<Settings<'static>, Failure> {
    Ok(Settings {
        optimizer: Optimizer {
            algorithm: Algorithm::Lbfgs,
            maxeval: BoundedU32::const_new::<400>(),
            ftol_abs: Some(StrictlyPositiveFinite::try_from(1e-14)?),
            xtol_rel: Some(StrictlyPositiveFinite::try_from(1e-12)?),
            ..
        },
        seed: 7,
        ..
    })
}

fn cobyla_settings() -> Result<Settings<'static>, Failure> {
    Ok(Settings {
        optimizer: Optimizer {
            algorithm: Algorithm::Cobyla,
            maxeval: BoundedU32::const_new::<4_000>(),
            ftol_abs: Some(StrictlyPositiveFinite::try_from(1e-12)?),
            xtol_rel: Some(StrictlyPositiveFinite::try_from(1e-10)?),
            ..
        },
        seed: 7,
        ..
    })
}

fn measure_value(form: &rasm_form_finding::Form, goal: Goal) -> f64 {
    let residual = match goal.measure {
        Measure::Position { node, target } => (form.positions[node] - target).norm(),
        Measure::Plane { node, plane } => plane.inverse_transform_point(&form.positions[node]).z,
        Measure::Length { edge, target } => form.lengths[edge] - target,
        Measure::Force { edge, target } => form.forces[edge] - target,
    };
    goal.weight * residual * residual
}

#[rstest]
#[case::position(0)]
#[case::plane(1)]
#[case::length(2)]
#[case::force(3)]
fn inverse_form_finding_recovers_exact_target_for_every_measure(#[case] mode: usize) -> Result<(), Failure> {
    let network = tent_network()?;
    let target_q = DVector::from_vec(vec![2.2, 3.1, 2.2, 3.1]);
    let target_form = densities::equilibrium(&network, target_q.as_view())?;
    let tilted = Isometry3::from_parts(target_form.positions[4].coords.into(), UnitQuaternion::from_axis_angle(&Vector3::x_axis(), FRAC_PI_4));
    let goals: Vec<Goal> = match mode {
        0 => vec![Goal { weight: 2.0, measure: Measure::Position { node: 4, target: target_form.positions[4] } }],
        1 => vec![Goal { weight: 2.0, measure: Measure::Plane { node: 4, plane: tilted } }],
        2 => vec![
            Goal { weight: 1.5, measure: Measure::Length { edge: 0, target: target_form.lengths[0] } },
            Goal { weight: 1.5, measure: Measure::Length { edge: 1, target: target_form.lengths[1] } },
        ],
        _ => vec![
            Goal { weight: 1.0, measure: Measure::Force { edge: 0, target: target_form.forces[0] } },
            Goal { weight: 1.0, measure: Measure::Force { edge: 1, target: target_form.forces[1] } },
        ],
    };
    let bounds = Bounds::try_new(RangeInclusive { start: 0.5, last: 8.0 })?;
    let mut space = NEBTreeMap::new("first", bounds);
    space.insert("second", bounds);
    let starts = DMatrix::from_column_slice(2, 2, &[1.0, 1.2, 4.5, 5.0]);
    let outcomes = optima(&network, &goals, &space, &["first", "second", "first", "second"], starts.as_view(), &lbfgs_settings()?)?;
    assert_eq!(outcomes.len(), 2, "one result per starting column");
    for outcome in outcomes {
        let optimum = outcome?;
        assert_abs_diff_eq!(optimum.solution.objective, 0.0, epsilon = 1e-11);
        let recomputed: f64 = goals.iter().map(|&goal| measure_value(&optimum.form, goal)).sum();
        assert_abs_diff_eq!(recomputed, optimum.solution.objective, epsilon = 1e-12);
    }
    Ok(())
}

#[test]
fn adjoint_gradient_optimum_agrees_with_derivative_free_solver_and_finite_differences() -> Result<(), Failure> {
    let network = tent_network()?;
    let tilted = Isometry3::from_parts(Vector3::new(0.1, -0.1, -0.35).into(), UnitQuaternion::from_axis_angle(&Vector3::y_axis(), 0.4));
    let goals = [
        Goal { weight: 3.0, measure: Measure::Position { node: 4, target: Point3::new(0.15, -0.1, -0.32) } },
        Goal { weight: 2.0, measure: Measure::Plane { node: 4, plane: tilted } },
        Goal { weight: 1.5, measure: Measure::Length { edge: 0, target: 1.5 } },
        Goal { weight: 0.5, measure: Measure::Force { edge: 1, target: 3.6 } },
    ];
    let bounds = Bounds::try_new(RangeInclusive { start: 0.1, last: 10.0 })?;
    let mut space = NEBTreeMap::new("first", bounds);
    space.insert("second", bounds);
    let starts = DMatrix::from_column_slice(2, 1, &[1.5, 1.5]);
    let grad_opt = optima(&network, &goals, &space, &["first", "second", "first", "second"], starts.as_view(), &lbfgs_settings()?)?
        .into_iter()
        .next()
        .ok_or(Failure::Missing("lbfgs optimum"))??;
    let free_opt = optima(&network, &goals, &space, &["first", "second", "first", "second"], starts.as_view(), &cobyla_settings()?)?
        .into_iter()
        .next()
        .ok_or(Failure::Missing("cobyla optimum"))??;

    assert!(grad_opt.solution.objective > 1e-4, "problem has non-zero residual so stationarity tests exact adjoint");
    assert!(
        (0.2..9.0).contains(&grad_opt.solution.point[0]) && (0.2..9.0).contains(&grad_opt.solution.point[1]),
        "optimum lies strictly inside bounds: {:?}",
        grad_opt.solution.point
    );
    assert_abs_diff_eq!(grad_opt.solution.objective, free_opt.solution.objective, epsilon = 1e-7);
    assert_abs_diff_eq!(grad_opt.solution.point[0], free_opt.solution.point[0], epsilon = 1e-4);
    assert_abs_diff_eq!(grad_opt.solution.point[1], free_opt.solution.point[1], epsilon = 1e-4);

    let eval_at = |first: f64, second: f64| -> Result<f64, Failure> {
        let form = densities::equilibrium(&network, DVector::from_vec(vec![first, second, first, second]).as_view())?;
        Ok(goals.iter().map(|&goal| measure_value(&form, goal)).sum())
    };
    let (first, second, step) = (grad_opt.solution.point[0], grad_opt.solution.point[1], 1e-6);
    let first_slope = (eval_at(first + step, second)? - eval_at(first - step, second)?) / (2.0 * step);
    let second_slope = (eval_at(first, second + step)? - eval_at(first, second - step)?) / (2.0 * step);
    assert_abs_diff_eq!(first_slope, 0.0, epsilon = 1e-5);
    assert_abs_diff_eq!(second_slope, 0.0, epsilon = 1e-5);
    Ok(())
}
