use core::assert_matches;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use nalgebra::{DMatrix, Vector2};
use rasm_numerical_analysis::regression::polynomial::fit;
use rasm_numerical_analysis::regression::{EstimationError, Options};
use rasm_numerical_analysis::roots::SearchControl;

use crate::affine::{self, DESIGN, TARGET};
use crate::{Failure, observations};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn influence_matches_independent_deleted_row_normal_equations() -> Result<(), Failure> {
    let (_, estimate) = affine::fit()?;
    let reading = &estimate.influence()?[0];
    let (deleted, press) = affine::deleted_rows()?;
    let gram = DESIGN.tr_mul(&DESIGN);
    let theta = Vector2::new(4.0, 1.8);
    let mse = 1.2;
    let cook = deleted.map(|fit| {
        let difference = theta - fit;
        difference.dot(&(gram * difference)) / (2.0 * mse)
    });
    let studentized = (TARGET - DESIGN * theta).zip_map(&DESIGN.column(1), |residual, site| residual / (mse * (1.0 - 0.1_f64.mul_add(site * site, 0.2))).sqrt());
    assert_abs_diff_eq!(reading.press, press.sum(), epsilon = 1.0e-11);
    assert_abs_diff_eq!(reading.cook.as_slice(), cook.as_slice(), epsilon = 1.0e-11);
    assert_abs_diff_eq!(reading.studentized.as_slice(), studentized.as_slice(), epsilon = 1.0e-11);
    assert_abs_diff_eq!(reading.aicc.ok_or(Location::caller())?, 5.0_f64.mul_add(0.72_f64.ln(), 10.0), epsilon = 1.0e-11);
    Ok(())
}

#[test]
fn exact_fit_has_zero_diagnostics_without_undefined_aicc() -> Result<(), Failure> {
    let (_, estimate) = fit(&observations(&[0.0, 1.0, 2.0, 3.0], &[0.0; 4], None)?, DMatrix::from_element(1, 1, 0), Options { .. }, SearchControl::default())?;
    let reading = &estimate.influence()?[0];
    assert_abs_diff_eq!(reading.studentized.as_slice(), [0.0; 4].as_slice(), epsilon = 1.0e-15);
    assert_abs_diff_eq!(reading.cook.as_slice(), [0.0; 4].as_slice(), epsilon = 1.0e-15);
    assert_abs_diff_eq!(reading.press, 0.0, epsilon = 1.0e-15);
    assert_eq!(reading.aicc, None);
    Ok(())
}

#[test]
fn deleting_unit_leverage_row_that_carries_entire_rank_is_refused() -> Result<(), Failure> {
    let (_, estimate) = fit(&observations(&[1.0, 0.0, 0.0], &[0.0; 3], None)?, DMatrix::from_element(1, 1, 1), Options { .. }, SearchControl::default())?;
    assert_abs_diff_eq!(estimate.leverage[0], 1.0, epsilon = 1.0e-15);
    assert_matches!(estimate.influence(), Err(errors) if matches!(errors.first(), EstimationError::Influence { response: 0, point: 0 }));
    Ok(())
}
