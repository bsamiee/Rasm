use core::{assert_matches, iter};
use std::collections::BTreeSet;

use approx::{assert_abs_diff_eq, assert_relative_eq};
use nalgebra::{DMatrix, DVector};
use num_dual::Dual64;
use proptest::property_test;
use rasm_numerical_analysis::regression::polynomial::{design, evaluate, fit, total_degree};
use rasm_numerical_analysis::regression::{EstimationError, Options, Regularization};
use rasm_numerical_analysis::roots::SearchControl;
use rasm_numerical_analysis::{AnalysisError, Observations};
use rstest::rstest;
use typed_floats::as_const;

use crate::{Failure, affine, assert_matrix_close, observations};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [DESIGN]

#[rstest]
#[case::univariate(1, 3, 4)]
#[case::trivariate(3, 2, 10)]
#[case::constant(3, 0, 1)]
fn total_degree_enumerates_each_admissible_monomial(#[case] dimensions: usize, #[case] degree: u8, #[case] count: usize) {
    let terms = total_degree(dimensions, degree);
    let actual = terms.as_slice().chunks_exact(dimensions).collect::<BTreeSet<_>>();
    assert_eq!((terms.shape(), actual.len()), ((dimensions, count), count));
    assert!(actual.iter().all(|powers| powers.iter().sum::<u8>() <= degree));
}

#[test]
fn design_builds_exact_multivariate_monomial_matrix() -> Result<(), Failure> {
    let exponents = DMatrix::from_column_slice(2, 3, &[0_u8, 0, 1, 0, 1, 2]);
    let sites = DMatrix::from_column_slice(2, 2, &[2.0, 3.0, -1.0, 4.0]);
    assert_matrix_close(&design(&exponents, &sites.as_view())?, &nalgebra::matrix![1.0, 2.0, 18.0; 1.0, -1.0, -16.0], 1.0e-15);
    Ok(())
}

// --- [FITTING]

#[test]
fn shifted_quadratic_recovers_raw_coefficients_and_dual_derivative() -> Result<(), Failure> {
    let x = [7.0, 8.0, 9.0, 10.0, 11.0];
    let y = x.map(|site: f64| 2.0_f64.mul_add(site * site, (-3.0_f64).mul_add(site, 5.0)));
    let (polynomial, _) = fit(&observations(&x, &y, None)?, DMatrix::from_row_slice(1, 3, &[0, 1, 2]), Options { .. }, SearchControl::default())?;
    assert_matrix_close(&polynomial.coefficients, &DMatrix::from_column_slice(3, 1, &[5.0, -3.0, 2.0]), 1.0e-10);
    let dual = evaluate(&polynomial, &DMatrix::from_element(1, 1, Dual64::new(3.0, 1.0)))?[(0, 0)];
    assert_abs_diff_eq!(dual.re, 14.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(dual.eps, 9.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn bivariate_mixed_quadratic_recovers_cross_and_square_coefficients() -> Result<(), Failure> {
    let sites = DMatrix::from_row_slice(2, 9, &[-1.0, -1.0, -1.0, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 2.0, 3.0, 4.0, 2.0, 3.0, 4.0, 2.0, 3.0, 4.0]);
    let values = DMatrix::from_row_slice(1, 9, &[-11.0, -18.5, -27.0, -1.0, -4.5, -9.0, 9.0, 9.5, 9.0]);
    let powers = DMatrix::from_column_slice(2, 6, &[0, 0, 1, 0, 0, 1, 2, 0, 1, 1, 0, 2]);
    let (polynomial, _) = fit(&Observations::new(sites, values, None)?, powers, Options { .. }, SearchControl::default())?;
    assert_matrix_close(&polynomial.coefficients, &DMatrix::from_column_slice(6, 1, &[3.0, 2.0, -1.0, 0.0, 4.0, -0.5]), 1.0e-10);
    Ok(())
}

#[test]
fn sparse_trivariate_polynomial_retains_unshifted_exponents() -> Result<(), Failure> {
    let sites = DMatrix::from_column_slice(3, 6, &[1.0, 2.0, 3.0, 2.0, 1.0, 1.0, 3.0, 4.0, 2.0, 2.0, 5.0, 4.0, 4.0, 2.0, 5.0, 1.0, 3.0, 2.0]);
    let values = DMatrix::from_row_slice(1, 6, &[16.0, 9.0, -4.0, -6.0, 77.0, -2.0]);
    let powers = DMatrix::from_column_slice(3, 3, &[1, 0, 1, 0, 2, 0, 0, 0, 1]);
    let (polynomial, _) = fit(&Observations::new(sites, values, None)?, powers, Options { .. }, SearchControl::default())?;
    assert_matrix_close(&polynomial.coefficients, &DMatrix::from_column_slice(3, 1, &[3.0, -2.0, 5.0]), 1.0e-10);
    assert_abs_diff_eq!(evaluate(&polynomial, &DMatrix::from_column_slice(3, 1, &[2.0, 3.0, 7.0]))?[(0, 0)], 59.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn polynomial_unconditioning_does_not_overflow_finite_ratio_of_large_powers() -> Result<(), Failure> {
    let x = [1.0e100, 2.0e100, 3.0e100, 4.0e100, 5.0e100, 6.0e100];
    let (polynomial, _) = fit(&observations(&x, &[1.0; 6], None)?, DMatrix::from_row_slice(1, 5, &[0, 1, 2, 3, 4]), Options { .. }, SearchControl::default())?;
    assert_matrix_close(&polynomial.coefficients, &DMatrix::from_column_slice(5, 1, &[1.0, 0.0, 0.0, 0.0, 0.0]), 1.0e-10);
    Ok(())
}

#[property_test]
fn weighted_normal_equations_and_hat_trace(#[strategy = proptest::collection::vec((-50_i32..51, 1_u32..10), 6..12)] readings: Vec<(i32, u32)>) {
    let obs = affine::weighted_observations(readings)?;
    let (_, estimate) = fit(&obs, DMatrix::from_row_slice(1, 2, &[0, 1]), Options { .. }, SearchControl::default()).map_err(Failure::from)?;
    let theta = &estimate.parameters;
    let weighted = iter::zip(obs.sites.iter(), obs.values.iter()).zip(obs.weights.iter()).map(|((&site, &target), &weight)| weight * theta[(1, 0)].mul_add(-site, target - theta[(0, 0)]));
    let residual = DVector::from_iterator(obs.weights.len(), weighted);
    assert_abs_diff_eq!(residual.sum(), 0.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(obs.sites.tr_dot(&residual), 0.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(estimate.leverage.sum(), 2.0, epsilon = 1.0e-12);
    assert!(estimate.leverage.iter().all(|leverage| (0.0..=1.0).contains(leverage)));
}

#[test]
fn saturated_fit_is_rejected_before_zero_residual_degrees_of_freedom() -> Result<(), Failure> {
    let result = fit(&observations(&[0.0, 1.0], &[1.0, 2.0], None)?, DMatrix::from_row_slice(1, 2, &[0, 1]), Options { .. }, SearchControl::default());
    assert_matches!(result, Err(errors) if matches!(errors.first(), EstimationError::Analysis(AnalysisError::Underdetermined { found: 2, needed: 3 })));
    Ok(())
}

#[test]
fn two_dimensional_raw_nullspace_preserves_orthogonality_after_conditioning() -> Result<(), Failure> {
    let sites = DMatrix::from_column_slice(3, 5, &[-2.0, -4.0, 6.0, -1.0, -2.0, 3.0, 0.0, 0.0, 0.0, 1.0, 2.0, -3.0, 2.0, 4.0, -6.0]);
    let obs = Observations::new(sites.clone(), DMatrix::from_row_slice(1, 5, &[-2.0, -1.0, 0.0, 1.0, 2.0]), None)?;
    let (_, estimate) = fit(&obs, DMatrix::identity(3, 3), Options { .. }, SearchControl::default())?;
    let null = &estimate.null_space;
    assert_eq!((estimate.rank(), null.shape()), (1, (3, 2)));
    assert_matrix_close(&(sites.transpose() * null), &DMatrix::zeros(5, 2), 1.0e-12);
    assert_matrix_close(&(null.transpose() * null), &DMatrix::identity(2, 2), 1.0e-12);
    assert_matrix_close(&estimate.parameters, &(DMatrix::from_column_slice(3, 1, &[1.0, 2.0, -3.0]) / 14.0), 1.0e-12);
    assert_abs_diff_eq!(estimate.leverage.sum(), 1.0, epsilon = 1.0e-12);
    Ok(())
}

#[rstest]
#[case::ridge(Regularization::Tikhonov(as_const!(StrictlyPositiveFinite, 1.0)))]
#[case::gcv(Regularization::Gcv)]
fn orthogonal_design_has_closed_form_shrinkage(#[case] regularization: Regularization) -> Result<(), Failure> {
    let (_, estimate) = fit(&observations(&[-1.0, -1.0, 1.0, 1.0], &[0.0, -2.0, 4.0, 2.0], None)?, DMatrix::from_row_slice(1, 2, &[0, 1]), Options { regularization, .. }, SearchControl::default())?;
    assert_relative_eq!(estimate.lambda, 1.0, max_relative = 1.0e-5);
    assert_matrix_close(&estimate.parameters, &DMatrix::from_column_slice(2, 1, &[0.8, 1.6]), 1.0e-5);
    assert_matrix_close(&estimate.leverage, &DVector::repeat(4, 0.4), 1.0e-5);
    Ok(())
}
