use core::num::NonZero;
use core::range::RangeInclusive;
use core::{assert_matches, iter};

use approx::{assert_abs_diff_eq, assert_relative_eq};
use nalgebra::{DMatrix, DVector, DVectorView, Matrix5};
use nonempty_collections::NEBTreeMap;
use num_dual::DualNum;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_numerical_analysis::Prediction;
use rasm_numerical_analysis::prediction::Band;
use rasm_numerical_analysis::regression::diagnostics::{Estimator, Uncertainty, observed_information};
use rasm_numerical_analysis::regression::nonlinear::{Model, least_squares};
use rasm_numerical_analysis::regression::polynomial::{fit, predict};
use rasm_numerical_analysis::regression::{EstimationError, Loss, Options};
use rasm_numerical_analysis::roots::SearchControl;
use rasm_stats::{Bounds, OpenUnitInterval};
use rstest::rstest;
use typed_floats::as_const;

use crate::affine::{self, DESIGN, INVERSE_GRAM};
use crate::{Failure, assert_matrix_close, observations};

// --- [FIXTURES] ------------------------------------------------------------------------

struct Curved;

impl Model for Curved {
    fn evaluate<D>(&self, site: DVectorView<'_, D>, parameters: DVectorView<'_, D>) -> D
    where D: DualNum<Primitive = f64> {
        parameters[0].powi(2) * site[0].clone()
    }
}

struct MixedCurvature;

impl Model for MixedCurvature {
    fn evaluate<D>(&self, site: DVectorView<'_, D>, parameters: DVectorView<'_, D>) -> D
    where D: DualNum<Primitive = f64> {
        parameters[0].powi(2) * site[0].clone() + parameters[0].clone() * site[0].powi(2)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [RESIDUAL_COVARIANCE]

#[rstest]
#[case::reduced(Estimator::ReducedChiSquare, DMatrix::from_diagonal(&DVector::from_column_slice(&[0.24, 0.12])), 1.2, 3.0)]
#[case::known(Estimator::Known(as_const!(StrictlyPositiveFinite, 2.0)), DMatrix::from_diagonal(&DVector::from_column_slice(&[0.8, 0.4])), 4.0, f64::INFINITY)]
fn classical_parameter_covariance_uses_noise_and_inverse_gram(#[case] estimator: Estimator, #[case] covariance: DMatrix<f64>, #[case] noise: f64, #[case] freedom: f64) -> Result<(), Failure> {
    let (_, estimate) = affine::fit()?;
    let reading = &estimate.uncertainty(estimator)?[0];
    assert_matrix_close(&reading.covariance, &covariance, 1.0e-12);
    assert_abs_diff_eq!(reading.noise, noise, epsilon = 1.0e-12);
    assert_relative_eq!(reading.freedom, freedom, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn hc3_matches_sandwich_with_leave_one_out_errors() -> Result<(), Failure> {
    let (_, estimate) = affine::fit()?;
    let (_, squared_residuals) = affine::deleted_rows()?;
    let projection = DESIGN * INVERSE_GRAM;
    let expected = projection.tr_mul(&(Matrix5::from_diagonal(&squared_residuals) * projection));
    assert_matrix_close(&estimate.uncertainty(Estimator::Hc3)?[0].covariance, &expected, 1.0e-12);
    Ok(())
}

#[test]
fn newey_west_matches_bartlett_kernel_sandwich() -> Result<(), Failure> {
    let residuals = [0.6, -1.2, 0.0, 1.2, -0.6];
    let kernel = Matrix5::from_fn(|row, column| residuals[row] * residuals[column] * (1.0 - row.abs_diff(column) as f64 / 3.0).max(0.0));
    let projection = DESIGN * INVERSE_GRAM;
    let expected = projection.tr_mul(&(kernel * projection)) * (5.0 / 3.0);
    let (_, estimate) = affine::fit()?;
    assert_matrix_close(&estimate.uncertainty(Estimator::NeweyWest { lags: const { NonZero::new(2).unwrap() } })?[0].covariance, &expected, 1.0e-12);
    Ok(())
}

// --- [OBSERVED_INFORMATION]

#[test]
fn observed_information_contains_residual_curvature_term() -> Result<(), Failure> {
    let obs = observations(&[1.0, 2.0, 3.0, 4.0], &[-6.0, 21.0, 30.0, 48.0], None)?;
    let space = NEBTreeMap::new("parameter", Bounds::try_new(RangeInclusive { start: 0.5, last: 5.0 })?);
    let solved = least_squares(&MixedCurvature, &obs, &space, DMatrix::from_element(1, 1, 2.0).as_view(), Options { .. }, SearchControl::default())?;
    assert_abs_diff_eq!(solved.estimate.parameters[(0, 0)], 2.0, epsilon = 1.0e-10);
    let reading = observed_information(&MixedCurvature, &obs, Loss::Squared, &solved.estimate)?;
    assert_abs_diff_eq!(reading.noise, 169.0 / 3.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(reading.covariance[(0, 0)], 169.0 / (3.0 * 1638.0), epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn indefinite_observed_information_does_not_report_negative_variance() -> Result<(), Failure> {
    let obs = observations(&[1.0, 2.0, 3.0, 4.0], &[1.0, 2.0, 3.0, 4.0], None)?;
    let space = NEBTreeMap::new("parameter", Bounds::try_new(RangeInclusive { start: -2.0, last: 2.0 })?);
    let solved = least_squares(&Curved, &obs, &space, DMatrix::zeros(1, 1).as_view(), Options { .. }, SearchControl::default())?;
    assert_abs_diff_eq!(solved.estimate.parameters[(0, 0)], 0.0, epsilon = 1.0e-12);
    let reading = observed_information(&Curved, &obs, Loss::Squared, &solved.estimate);
    assert_matches!(reading, Err(errors) if matches!(errors.first(), EstimationError::Information { curvature } if (*curvature + 120.0).abs() < 1.0e-10));
    Ok(())
}

// --- [PREDICTION_BANDS]

#[test]
fn finite_freedom_confidence_band_uses_student_quantile() -> Result<(), Failure> {
    let prediction = Prediction::new(DVector::from_element(1, 5.0), DVector::from_element(1, 4.0), DVector::from_element(1, 5.0), 1.0)?;
    let level = const { OpenUnitInterval::try_new(0.5).ok().unwrap() };
    let confidence = prediction.bands(level, Band::Confidence)?[0];
    let predicted = prediction.bands(level, Band::Prediction)?[0];
    assert_abs_diff_eq!([confidence.start, confidence.last], [3.0, 7.0], epsilon = 1.0e-12);
    assert_abs_diff_eq!([predicted.start, predicted.last], [2.0, 8.0], epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn known_noise_prediction_band_uses_normal_quantile_and_weights() -> Result<(), Failure> {
    let (polynomial, _) = affine::fit()?;
    let reading = Uncertainty { parameters: DVector::from_column_slice(&[4.0, 1.8]), covariance: DMatrix::from_row_slice(2, 2, &[1.0, -0.2, -0.2, 0.5]), noise: 4.0, freedom: f64::INFINITY };
    let prediction = predict(&polynomial, &reading, &DMatrix::from_element(1, 1, 2.0), Some(&[as_const!(StrictlyPositiveFinite, 4.0)]))?;
    assert_abs_diff_eq!(prediction.mean[0], 7.6, epsilon = 1.0e-12);
    assert_abs_diff_eq!(prediction.variance[0], 2.2, epsilon = 1.0e-12);
    assert_abs_diff_eq!(prediction.noise[0], 1.0, epsilon = 1.0e-12);
    let interval = prediction.bands(const { OpenUnitInterval::try_new(0.95).ok().unwrap() }, Band::Prediction)?[0];
    assert_abs_diff_eq!(interval.start, (-1.959_963_984_540_054_f64).mul_add(3.2_f64.sqrt(), 7.6), epsilon = 1.0e-10);
    assert_abs_diff_eq!(interval.last, 1.959_963_984_540_054_f64.mul_add(3.2_f64.sqrt(), 7.6), epsilon = 1.0e-10);
    Ok(())
}

#[property_test]
fn weighted_covariance_is_psd_and_prediction_interval_contains_confidence(#[strategy = proptest::collection::vec((-20_i32..21, 1_u32..6), 5..10)] readings: Vec<(i32, u32)>) {
    let (polynomial, estimate) = fit(&affine::weighted_observations(readings)?, DMatrix::from_row_slice(1, 2, &[0, 1]), Options { .. }, SearchControl::default()).map_err(Failure::from)?;
    let reading = &estimate.uncertainty(Estimator::ReducedChiSquare).map_err(Failure::from)?[0];
    let covariance = &reading.covariance;
    assert_matrix_close(covariance, &covariance.transpose(), 1.0e-10);
    prop_assert!(covariance.clone().symmetric_eigen().eigenvalues.iter().all(|&entry| entry >= -1.0e-10), "covariance must be positive semidefinite: {covariance:?}");
    let prediction = predict(&polynomial, reading, &DMatrix::from_row_slice(1, 3, &[-2.0, 0.0, 3.0]), None).map_err(Failure::from)?;
    let level = const { OpenUnitInterval::try_new(0.95).ok().unwrap() };
    let confidence = prediction.bands(level, Band::Confidence)?;
    let predicted = prediction.bands(level, Band::Prediction)?;
    prop_assert_eq!((confidence.len(), predicted.len()), (3, 3));
    prop_assert!(
        iter::zip(&confidence, &predicted).all(|(confidence_span, prediction_span)| prediction_span.start <= confidence_span.start && confidence_span.last <= prediction_span.last),
        "confidence {confidence:?} must be contained in prediction {predicted:?}"
    );
}
