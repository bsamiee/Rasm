use core::assert_matches;

use approx::assert_abs_diff_eq;
use nalgebra::{DMatrix, DVector};
use rasm_regression::{Options, RegressionError, fit, influence};

use crate::{Failure, assert_matrix_close, observations};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn exact_fit_has_zero_diagnostics_without_undefined_aicc() -> Result<(), Failure> {
    let (_, estimate) = fit(&observations(&[0.0, 1.0, 2.0, 3.0], &[0.0; 4], None)?, DMatrix::from_element(1, 1, 0), Options { .. }, (None, None))?;
    let readings = influence(&estimate)?;
    assert_matrix_close(&readings[0].studentized, &DVector::zeros(4), 1.0e-15);
    assert_matrix_close(&readings[0].cook, &DVector::zeros(4), 1.0e-15);
    assert_abs_diff_eq!(readings[0].press, 0.0, epsilon = 1.0e-15);
    assert_eq!(readings[0].aicc, None);
    Ok(())
}

#[test]
fn influence_matches_independent_deleted_row_normal_equations() -> Result<(), Failure> {
    let x = [-2.0, -1.0, 0.0, 1.0, 2.0];
    let y = [1.0, 1.0, 4.0, 7.0, 7.0];
    let design = DMatrix::from_columns(&[DVector::repeat(5, 1.0), DVector::from_column_slice(&x)]);
    let target = DVector::from_column_slice(&y);
    let gram = design.transpose() * &design;
    let theta = DVector::from_column_slice(&[4.0, 1.8]);
    let errors = &target - &design * &theta;
    let mse = 1.2;
    let (_, estimate) = fit(&observations(&x, &y, None)?, DMatrix::from_row_slice(1, 2, &[0, 1]), Options { .. }, (None, None))?;
    let readings = influence(&estimate)?;
    let (press, cook): (Vec<_>, Vec<_>) = (0..5)
        .map(|deleted| -> Result<_, Failure> {
            let retained = design.clone().remove_row(deleted);
            let observed = target.clone().remove_row(deleted);
            let deleted_fit = (&retained.transpose() * &retained).lu().solve(&(&retained.transpose() * observed)).ok_or(Failure::Singular)?;
            let difference = &theta - &deleted_fit;
            Ok(((y[deleted] - (design.row(deleted) * deleted_fit)[0]).powi(2), difference.dot(&(&gram * &difference)) / (2.0 * mse)))
        })
        .collect::<Result<Vec<_>, _>>()?
        .into_iter()
        .unzip();
    assert_abs_diff_eq!(readings[0].press, press.iter().sum::<f64>(), epsilon = 1.0e-11);
    assert_matrix_close(&readings[0].cook, &DVector::from_vec(cook), 1.0e-11);
    let studentized = errors.zip_map(&DVector::from_iterator(5, x.iter().map(|site| 0.1_f64.mul_add(site * site, 0.2))), |residual, leverage| residual / (mse * (1.0 - leverage)).sqrt());
    assert_matrix_close(&readings[0].studentized, &studentized, 1.0e-11);
    assert_abs_diff_eq!(readings[0].aicc.ok_or(Failure::Singular)?, 5.0_f64.mul_add(0.72_f64.ln(), 10.0), epsilon = 1.0e-11);
    Ok(())
}

#[test]
fn deleting_unit_leverage_row_that_carries_entire_rank_is_refused() -> Result<(), Failure> {
    let (_, estimate) = fit(&observations(&[1.0, 0.0, 0.0], &[0.0; 3], None)?, DMatrix::from_element(1, 1, 1), Options { .. }, (None, None))?;
    assert_abs_diff_eq!(estimate.leverage[0], 1.0, epsilon = 1.0e-15);
    assert_matches!(influence(&estimate), Err(errors) if matches!(errors.first(), RegressionError::Influence { response: 0, point: 0 }));
    Ok(())
}
