use core::assert_matches;
use core::cell::Cell;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU32;
use itertools::Either;
use nalgebra::{DVector, dvector};
use nlopt::Algorithm;
use nonempty_collections::{NEBTreeMap, nebtm, nev};
use rasm_optimization::{Constraint, Input, OptimizeError, Optimizer, Relation, Settings, Target, optimize};
use rasm_stats::Bounds;
use rstest::rstest;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn settings(algorithm: Algorithm) -> Result<Settings<'static>, Failure> {
    Ok(Settings { optimizer: Optimizer { algorithm, maxeval: BoundedU32::const_new::<5_000>(), xtol_rel: Some(StrictlyPositiveFinite::try_from(1.0e-9)?), .. }, seed: 17, .. })
}

fn plane() -> Result<NEBTreeMap<usize, Bounds>, Failure> {
    let bounds = Bounds::try_new(RangeInclusive { start: -5.0, last: 5.0 })?;
    Ok(nebtm![0 => bounds, 1 => bounds])
}

#[test]
fn lbfgs_minimizes_rosenbrock_valley() -> Result<(), Failure> {
    let solution = optimize(
        &plane()?,
        dvector![-1.2, 1.0],
        Target::Minimize,
        |point, gradient| {
            let [x, y] = [point[0], point[1]];
            let residual = x.mul_add(-x, y);
            if let Some(gradient) = gradient {
                gradient.copy_from_slice(&[(-400.0 * x).mul_add(residual, 2.0 * (x - 1.0)), 200.0 * residual]);
            }
            Ok::<_, !>(100.0_f64.mul_add(residual.powi(2), (1.0 - x).powi(2)))
        },
        &settings(Algorithm::Lbfgs)?,
    )
    .map_err(Failure::Nonlinear)?;
    assert_abs_diff_eq!(solution.point.as_slice(), [1.0, 1.0].as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(solution.objective, 0.0, epsilon = 1.0e-10);
    Ok(())
}

#[rstest]
#[case::cobyla(Algorithm::Cobyla)]
#[case::slsqp(Algorithm::Slsqp)]
fn constrained_maximization_finds_support_point_of_unit_ball(#[case] algorithm: Algorithm) -> Result<(), Failure> {
    let constraint = |result: &mut [f64], point: &[f64], gradient: Option<&mut [f64]>, (): &mut ()| {
        result[0] = point[0].mul_add(point[0], point[1].powi(2)) - 1.0;
        if let Some(gradient) = gradient {
            gradient.copy_from_slice(&[2.0 * point[0], 2.0 * point[1]]);
        }
    };
    let settings =
        Settings { constraints: vec![Constraint { relation: Relation::Inequality, tolerances: nev![Some(StrictlyPositiveFinite::try_from(1.0e-8)?)], evaluate: &constraint }], ..settings(algorithm)? };
    let solution = optimize(
        &plane()?,
        dvector![0.1, 0.1],
        Target::Maximize,
        |point, gradient| {
            if let Some(gradient) = gradient {
                gradient.copy_from_slice(&[3.0, 4.0]);
            }
            Ok::<_, !>(point[0].mul_add(3.0, point[1] * 4.0))
        },
        &settings,
    )
    .map_err(Failure::Nonlinear)?;
    assert_abs_diff_eq!(solution.point.as_slice(), [0.6, 0.8].as_slice(), epsilon = 1.0e-5);
    assert_abs_diff_eq!(solution.point.norm(), 1.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(solution.objective, 5.0, epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn equality_constrained_minimum_is_orthogonal_projection() -> Result<(), Failure> {
    let constraint = |result: &mut [f64], point: &[f64], gradient: Option<&mut [f64]>, (): &mut ()| {
        result[0] = point[0] + point[1] - 1.0;
        if let Some(gradient) = gradient {
            gradient.copy_from_slice(&[1.0, 1.0]);
        }
    };
    let settings = Settings {
        constraints: vec![Constraint { relation: Relation::Equality, tolerances: nev![Some(StrictlyPositiveFinite::try_from(1.0e-8)?)], evaluate: &constraint }],
        ..settings(Algorithm::Slsqp)?
    };
    let solution = optimize(
        &plane()?,
        dvector![0.8, 0.2],
        Target::Minimize,
        |point, gradient| {
            if let Some(gradient) = gradient {
                gradient.copy_from_slice(&[2.0 * point[0], 2.0 * point[1]]);
            }
            Ok::<_, !>(point[0].mul_add(point[0], point[1].powi(2)))
        },
        &settings,
    )
    .map_err(Failure::Nonlinear)?;
    assert_abs_diff_eq!(solution.point.as_slice(), [0.5, 0.5].as_slice(), epsilon = 1.0e-7);
    assert_abs_diff_eq!(solution.objective, 0.5, epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn bounded_global_search_escapes_inferior_local_well() -> Result<(), Failure> {
    let space = NEBTreeMap::new(0, Bounds::try_new(RangeInclusive { start: -2.0, last: 2.0 })?);
    let solution = optimize(
        &space,
        dvector![-1.0],
        Target::Minimize,
        |point, _| {
            let x = point[0];
            Ok::<_, !>((x - 1.0).powi(2) * (x + 1.0).mul_add(x + 1.0, 0.2))
        },
        &settings(Algorithm::Direct)?,
    )
    .map_err(Failure::Nonlinear)?;
    assert_abs_diff_eq!(solution.point.as_slice(), [1.0].as_slice(), epsilon = 1.0e-4);
    assert_abs_diff_eq!(solution.objective, 0.0, epsilon = 1.0e-8);
    Ok(())
}

#[test]
fn objective_error_is_returned_without_reinvoking_user_callback() -> Result<(), Failure> {
    #[derive(Debug, PartialEq, Eq, thiserror::Error)]
    #[error("objective domain failure")]
    struct DomainFailure;

    let calls = Cell::new(0_u32);
    let outcome = optimize(
        &plane()?,
        dvector![0.0, 0.0],
        Target::Minimize,
        |_, _| {
            calls.set(calls.get() + 1);
            Err(DomainFailure)
        },
        &settings(Algorithm::Cobyla)?,
    );
    assert_matches!(outcome, Err(Either::Left(DomainFailure)));
    assert_eq!(calls.get(), 1);
    Ok(())
}

#[test]
fn input_validation_aggregates_start_and_step_refusals_before_callback() -> Result<(), Failure> {
    let calls = Cell::new(0_u32);
    let got = optimize(
        &plane()?,
        DVector::from_vec(vec![9.0]),
        Target::Minimize,
        |_, _| {
            calls.set(calls.get() + 1);
            Ok::<_, !>(0.0)
        },
        &Settings { initial_step: Some(dvector![0.0]), ..settings(Algorithm::Cobyla)? },
    );
    assert_matches!(got, Err(Either::Right(errors)) if errors.len().get() == 4
        && errors.iter().any(|err| matches!(err, OptimizeError::Shape { input: Input::Start, expected: 2, found: 1 }))
        && errors.iter().any(|err| matches!(err, OptimizeError::Shape { input: Input::InitialStep, expected: 2, found: 1 }))
        && errors.iter().any(|err| matches!(err, OptimizeError::Entry { input: Input::Start, index: 0 }))
        && errors.iter().any(|err| matches!(err, OptimizeError::Entry { input: Input::InitialStep, index: 0 })));
    assert_eq!(calls.get(), 0);
    Ok(())
}
