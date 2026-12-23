use core::num::NonZero;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use nalgebra::{DMatrix, DVector, DVectorView};
use nonempty_collections::{NEBTreeMap, nebtm};
use num_dual::DualNum;
use rasm_numerical_analysis::Observations;
use rasm_numerical_analysis::regression::diagnostics::{Uncertainty, propagate};
use rasm_numerical_analysis::regression::nonlinear::{Model, Separable, least_squares, log_density, separable};
use rasm_numerical_analysis::regression::{Loss, Options, Regularization};
use rasm_numerical_analysis::roots::SearchControl;
use rasm_stats::Bounds;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Failure, assert_matrix_close, observations};

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [MODELS]

struct Affine;

impl Model for Affine {
    fn evaluate<D>(&self, site: DVectorView<'_, D>, parameters: DVectorView<'_, D>) -> D
    where D: DualNum<Primitive = f64> {
        parameters[0].clone() + parameters[1].clone() * site[0].clone()
    }
}

struct Coupled;

impl Separable for Coupled {
    fn terms(&self) -> usize { 1 }

    fn basis<D>(&self, site: DVectorView<'_, D>, shape: DVectorView<'_, D>, _term: usize) -> D
    where D: DualNum<Primitive = f64> {
        site[0].clone() + shape[0].clone()
    }
}

struct Exponential;

impl Model for Exponential {
    fn evaluate<D>(&self, site: DVectorView<'_, D>, parameters: DVectorView<'_, D>) -> D
    where D: DualNum<Primitive = f64> {
        parameters[1].clone() + parameters[2].clone() * (-(parameters[0].clone() * site[0].clone())).exp()
    }
}

impl Separable for Exponential {
    fn terms(&self) -> usize { 2 }

    fn basis<D>(&self, site: DVectorView<'_, D>, shape: DVectorView<'_, D>, term: usize) -> D
    where D: DualNum<Primitive = f64> {
        match term {
            0 => D::from(1.0),
            _ => (-(shape[0].clone() * site[0].clone())).exp(),
        }
    }
}

// --- [OBSERVATIONS]

fn coupled_observations() -> Result<Observations, Failure> {
    let x = [1.0, 1.1, 1.2, 1.3, 1.4, 1.5];
    observations(&x, &x.map(|site| 3.0 * (site + 2.0)), None)
}

fn exponential_observations() -> Result<Observations, Failure> {
    let x = [0.0, 0.5, 1.0, 1.5, 2.0, 3.0, 4.0, 6.0];
    observations(&x, &x.map(|site| 4.0_f64.mul_add((-0.8_f64 * site).exp(), 2.5)), None)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [JOINT_FIT]

#[test]
fn constrained_fit_reports_active_bound_when_optimum_is_outside() -> Result<(), Failure> {
    let space = nebtm![
        0 => Bounds::try_new(RangeInclusive { start: 0.0, last: 1.0 })?,
        1 => Bounds::try_new(RangeInclusive { start: 0.0, last: 4.0 })?,
    ];
    let fit = least_squares(
        &Affine,
        &observations(&[-2.0, -1.0, 0.0, 1.0, 2.0], &[1.0, 2.0, 3.0, 4.0, 5.0], None)?,
        &space,
        DMatrix::from_column_slice(2, 1, &[0.5, 2.0]).as_view(),
        Options { .. },
        SearchControl::default(),
    )?;
    assert_matrix_close(&fit.estimate.parameters, &DMatrix::from_column_slice(2, 1, &[1.0, 1.0]), 1.0e-5);
    assert_eq!(fit.active, vec![0]);
    Ok(())
}

#[test]
fn joint_exponential_multistart_search_recovers_independent_parameters() -> Result<(), Failure> {
    let space = nebtm![
        0 => Bounds::try_new(RangeInclusive { start: 0.05, last: 2.0 })?,
        1 => Bounds::try_new(RangeInclusive { start: 0.0, last: 5.0 })?,
        2 => Bounds::try_new(RangeInclusive { start: 0.0, last: 8.0 })?,
    ];
    let starts = DMatrix::from_column_slice(3, 2, &[0.4, 2.0, 3.0, 1.4, 3.5, 6.0]);
    let solution = least_squares(&Exponential, &exponential_observations()?, &space, starts.as_view(), Options { .. }, SearchControl::default())?;
    assert_matrix_close(&solution.estimate.parameters, &DMatrix::from_column_slice(3, 1, &[0.8, 2.5, 4.0]), 1.0e-5);
    assert_abs_diff_eq!(solution.estimate.residuals.norm(), 0.0, epsilon = 1.0e-5);
    assert_eq!(solution.active, Vec::<usize>::new());
    Ok(())
}

// --- [SEPARABLE_FIT]

#[test]
fn ridge_profile_moves_shape_and_coefficient_to_penalized_optimum() -> Result<(), Failure> {
    let obs = coupled_observations()?;
    let lambda = 0.01;
    let (target_sum, site_sum) = (obs.values.sum(), obs.sites.sum());
    let cross = obs.sites.dot(&obs.values);
    let norm = obs.sites.norm_squared() + lambda;
    let count = obs.sites.ncols() as f64;
    let optimum = target_sum.mul_add(-norm, cross * site_sum) / count.mul_add(-cross, target_sum * site_sum);
    let coefficient = target_sum.mul_add(optimum, cross) / count.mul_add(optimum * optimum, (2.0 * site_sum).mul_add(optimum, norm));
    let space = NEBTreeMap::new("shape", Bounds::try_new(RangeInclusive { start: 0.0, last: 4.0 })?);
    let options = Options { regularization: Regularization::Tikhonov(StrictlyPositiveFinite::new(lambda)?), .. };
    let solution = separable(&Coupled, &obs, &space, DMatrix::from_element(1, 1, 1.0).as_view(), options, SearchControl::default())?;
    assert_matrix_close(&solution.estimate.parameters, &DMatrix::from_column_slice(2, 1, &[optimum, coefficient]), 1.0e-5);
    Ok(())
}

#[test]
fn robust_profile_recovers_huber_slope_and_intercept_with_center_outlier() -> Result<(), Failure> {
    let x = [-2.0, -1.0, 0.0, 1.0, 2.0];
    let y = [0.0, 3.0, 106.0, 9.0, 12.0];
    let space = NEBTreeMap::new("shape", Bounds::try_new(RangeInclusive { start: 0.0, last: 4.0 })?);
    let options = Options { loss: Loss::Huber(as_const!(StrictlyPositiveFinite, 1.0)), iterations: const { NonZero::new(200).unwrap() }, .. };
    let solution = separable(&Coupled, &observations(&x, &y, None)?, &space, DMatrix::from_element(1, 1, 1.0).as_view(), options, SearchControl::default())?;
    assert_matrix_close(&solution.estimate.parameters, &DMatrix::from_column_slice(2, 1, &[6.25 / 3.0, 3.0]), 1.0e-5);
    Ok(())
}

#[test]
fn separable_exponential_offset_and_amplitude_recovered() -> Result<(), Failure> {
    let space = NEBTreeMap::new("decay", Bounds::try_new(RangeInclusive { start: 0.05, last: 2.0 })?);
    let solution = separable(&Exponential, &exponential_observations()?, &space, DMatrix::from_row_slice(1, 2, &[0.4, 1.4]).as_view(), Options { .. }, SearchControl::default())?;
    assert_matrix_close(&solution.estimate.parameters, &DMatrix::from_column_slice(3, 1, &[0.8, 2.5, 4.0]), 1.0e-5);
    assert_abs_diff_eq!(solution.estimate.residuals.norm(), 0.0, epsilon = 1.0e-5);
    Ok(())
}

#[test]
fn varpro_coupled_basis_profiles_coefficient_motion_instead_of_fixed_coefficients() -> Result<(), Failure> {
    let space = NEBTreeMap::new("shape", Bounds::try_new(RangeInclusive { start: 0.0, last: 4.0 })?);
    let starts = DMatrix::from_element(1, 1, 1.0);
    let solution = separable(&Coupled, &coupled_observations()?, &space, starts.as_view(), Options { steps: const { NonZero::new(25).unwrap() }, .. }, SearchControl::default())?;
    assert_matrix_close(&solution.estimate.parameters, &DMatrix::from_column_slice(2, 1, &[2.0, 3.0]), 1.0e-5);
    assert_abs_diff_eq!(solution.minima.first().cost, 0.0, epsilon = 1.0e-10);
    Ok(())
}

// --- [INFERENCE]

#[test]
fn gaussian_log_density_matches_weighted_quadratic_and_gradient() -> Result<(), Failure> {
    let x = [-1.0, 0.0, 2.0];
    let y = [1.0, 4.0, 6.0];
    let weights = [2.0, 1.0, 3.0];
    let obs = observations(&x, &y, Some(&weights))?;
    let density = log_density(&Affine, &obs, as_const!(StrictlyPositiveFinite, 2.0))?;
    let mut gradient = [0.0; 2];
    let actual = density(&[3.0, 1.0], &mut gradient);
    assert_abs_diff_eq!(actual, -0.75, epsilon = 1.0e-12);
    assert_abs_diff_eq!(gradient, [0.5, 2.0], epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn delta_method_combines_parameter_and_site_uncertainty() -> Result<(), Failure> {
    let uncertainty = Uncertainty { parameters: DVector::from_column_slice(&[2.0, 3.0]), covariance: DMatrix::from_row_slice(2, 2, &[1.0, -0.2, -0.2, 0.25]), noise: 2.0, freedom: 7.0 };
    let sites = DMatrix::from_row_slice(1, 2, &[2.0, 4.0]);
    let site_covariance = DMatrix::from_element(1, 1, 0.1);
    let prediction = propagate(&Affine, &uncertainty, sites.as_view(), Some(&site_covariance), Some(&[as_const!(StrictlyPositiveFinite, 2.0), as_const!(StrictlyPositiveFinite, 4.0)]))?;
    assert_matrix_close(&prediction.mean, &DVector::from_column_slice(&[8.0, 14.0]), 1.0e-12);
    assert_matrix_close(&prediction.variance, &DVector::from_column_slice(&[2.1, 4.3]), 1.0e-12);
    assert_matrix_close(&prediction.noise, &DVector::from_column_slice(&[1.0, 0.5]), 1.0e-12);
    Ok(())
}
