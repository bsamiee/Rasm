use core::assert_matches;
use core::cell::Cell;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU32;
use itertools::Either;
use nalgebra::{Vector2, dvector, vector};
use nlopt::{Algorithm, MObjFn, Target};
use nonempty_collections::nev;
use rasm_optimization::nonlinear::{Constraint, Optimizer, Relation, Settings};
use rasm_optimization::{Input, OptimizeError};
use rstest::rstest;
use typed_floats::as_const;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

const SQUARE_BOUNDS: [RangeInclusive<f64>; 2] = [RangeInclusive { start: -5.0, last: 5.0 }; 2];

fn settings(algorithm: Algorithm) -> Settings<'static> {
    Settings { optimizer: Optimizer { algorithm, maxeval: BoundedU32::const_new::<5_000>(), xtol_rel: Some(as_const!(StrictlyPositiveFinite, 1.0e-9)), .. }, seed: 17, .. }
}

fn constrained(algorithm: Algorithm, relation: Relation, evaluate: &(dyn MObjFn<()> + Sync)) -> Settings<'_> {
    Settings { constraints: vec![Constraint { relation, tolerances: nev![Some(as_const!(StrictlyPositiveFinite, 1.0e-8))], evaluate }], ..settings(algorithm) }
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [OPTIMA]

#[rstest]
#[case::cobyla(Algorithm::Cobyla)]
#[case::slsqp(Algorithm::Slsqp)]
fn constrained_maximization_finds_support_point_of_unit_ball(#[case] algorithm: Algorithm) -> Result<(), Failure> {
    let constraint = |result: &mut [f64], point: &[f64], gradient: Option<&mut [f64]>, (): &mut ()| {
        result[0] = point[0].mul_add(point[0], point[1].powi(2)) - 1.0;
        gradient.into_iter().for_each(|output| output.copy_from_slice(&[2.0 * point[0], 2.0 * point[1]]));
    };
    let normal = vector![3.0, 4.0];
    let solution = constrained(algorithm, Relation::Inequality, &constraint).optimize(SQUARE_BOUNDS, dvector![0.1, 0.1], Target::Maximize, |point, gradient| {
        gradient.into_iter().for_each(|output| output.copy_from_slice(normal.as_slice()));
        Ok::<_, !>(normal.dot(&Vector2::from_column_slice(point)))
    })?;
    assert_abs_diff_eq!(solution.point.as_slice(), normal.normalize().as_slice(), epsilon = 1.0e-5);
    assert_abs_diff_eq!(solution.point.norm(), 1.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(solution.objective, normal.norm(), epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn equality_constrained_minimum_is_orthogonal_projection() -> Result<(), Failure> {
    let constraint = |result: &mut [f64], point: &[f64], gradient: Option<&mut [f64]>, (): &mut ()| {
        result[0] = point[0] + point[1] - 1.0;
        gradient.into_iter().for_each(|output| output.copy_from_slice(&[1.0, 1.0]));
    };
    let solution = constrained(Algorithm::Slsqp, Relation::Equality, &constraint).optimize(SQUARE_BOUNDS, dvector![0.8, 0.2], Target::Minimize, |point, gradient| {
        gradient.into_iter().for_each(|output| output.copy_from_slice(&[2.0 * point[0], 2.0 * point[1]]));
        Ok::<_, !>(point[0].mul_add(point[0], point[1].powi(2)))
    })?;
    assert_abs_diff_eq!(solution.point.as_slice(), [0.5, 0.5].as_slice(), epsilon = 1.0e-7);
    assert_abs_diff_eq!(solution.objective, 0.5, epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn lbfgs_minimizes_rosenbrock_valley() -> Result<(), Failure> {
    let solution = settings(Algorithm::Lbfgs).optimize(SQUARE_BOUNDS, dvector![-1.2, 1.0], Target::Minimize, |point, gradient| {
        let [x, y] = [point[0], point[1]];
        let residual = x.mul_add(-x, y);
        gradient.into_iter().for_each(|output| output.copy_from_slice(&[(-400.0 * x).mul_add(residual, 2.0 * (x - 1.0)), 200.0 * residual]));
        Ok::<_, !>(100.0_f64.mul_add(residual.powi(2), (1.0 - x).powi(2)))
    })?;
    assert_abs_diff_eq!(solution.point.as_slice(), [1.0, 1.0].as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(solution.objective, 0.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn bounded_global_search_escapes_inferior_local_well() -> Result<(), Failure> {
    let solution = settings(Algorithm::Direct).optimize([RangeInclusive { start: -2.0, last: 2.0 }], dvector![-1.0], Target::Minimize, |point, _| {
        let x = point[0];
        Ok::<_, !>((x - 1.0).powi(2) * (x + 1.0).mul_add(x + 1.0, 0.2))
    })?;
    assert_abs_diff_eq!(solution.point.as_slice(), [1.0].as_slice(), epsilon = 1.0e-4);
    assert_abs_diff_eq!(solution.objective, 0.0, epsilon = 1.0e-8);
    Ok(())
}

// --- [CALLBACKS]

#[test]
fn input_validation_aggregates_start_and_step_refusals_before_callback() {
    let calls = Cell::new(0_u32);
    let got = (Settings { initial_step: Some(dvector![0.0]), ..settings(Algorithm::Cobyla) }).optimize(SQUARE_BOUNDS, dvector![9.0], Target::Minimize, |_, _| {
        calls.set(calls.get() + 1);
        Ok::<_, !>(0.0)
    });
    assert_matches!(got, Err(Either::Right(errors)) if errors.len().get() == 4
        && errors.iter().any(|err| matches!(err, OptimizeError::Shape { input: Input::Start, expected: 2, found: 1 }))
        && errors.iter().any(|err| matches!(err, OptimizeError::Shape { input: Input::InitialStep, expected: 2, found: 1 }))
        && errors.iter().any(|err| matches!(err, OptimizeError::Entry { input: Input::Start, index: 0 }))
        && errors.iter().any(|err| matches!(err, OptimizeError::Entry { input: Input::InitialStep, index: 0 })));
    assert_eq!(calls.get(), 0);
}

#[test]
fn objective_error_is_returned_without_reinvoking_user_callback() {
    #[derive(Debug)]
    struct DomainFailure;

    let calls = Cell::new(0_u32);
    let outcome = settings(Algorithm::Cobyla).optimize(SQUARE_BOUNDS, dvector![0.0, 0.0], Target::Minimize, |_, _| {
        calls.set(calls.get() + 1);
        Err(DomainFailure)
    });
    assert_matches!(outcome, Err(Either::Left(DomainFailure)));
    assert_eq!(calls.get(), 1);
}
