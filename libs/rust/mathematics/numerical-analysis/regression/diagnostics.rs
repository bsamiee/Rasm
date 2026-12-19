use core::cmp::Ordering;
use core::iter;
use core::num::NonZero;

use faer::linalg::evd::EvdError;
use faer::{MatRef, Side};
use itertools::{Itertools as _, izip};
use nalgebra::{ComplexField, DMatrix, DMatrixView, DVector};
use nonempty_collections::NEVec;
use num_dual::{Dual2DVec64, DualDVec64, gradient, hessian};
use rayon::iter::{IndexedParallelIterator as _, ParallelIterator as _};
use serde::{Deserialize, Serialize};
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use super::least_squares::scales;
use super::nonlinear::{Model, single_response};
use super::{Estimate, EstimationError, Loss};
use crate::{AnalysisError, Input, Observations, Placement, Prediction};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Estimator {
    ReducedChiSquare,
    Known(StrictlyPositiveFinite),
    Hc3,
    NeweyWest { lags: NonZero<usize> },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Uncertainty {
    pub parameters: DVector<f64>,
    pub covariance: DMatrix<f64>,
    pub noise: f64,
    pub freedom: f64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Influence {
    pub studentized: DVector<f64>,
    pub cook: DVector<f64>,
    pub press: f64,
    pub aicc: Option<f64>,
}

impl Uncertainty {
    pub(super) fn refused(&self, points: usize, weights: Option<&[StrictlyPositiveFinite]>) -> [Result<(), EstimationError>; 2] {
        let parameters = self.parameters.len();
        [
            (self.covariance.shape() == (parameters, parameters)).ok_or(AnalysisError::Shape { input: Input::Covariance, expected: parameters, found: self.covariance.nrows() }.into()),
            weights.map_or(Ok(()), |weights| (weights.len() == points).ok_or(AnalysisError::Shape { input: Input::Weights, expected: points, found: weights.len() }.into())),
        ]
    }

    pub(super) fn noises(&self, weights: Option<&[StrictlyPositiveFinite]>, points: usize) -> DVector<f64> {
        DVector::from_fn(points, |point, _| weights.map_or(self.noise, |weights| self.noise / weights[point].get()))
    }
}

pub fn propagate<M>(
    model: &M,
    uncertainty: &Uncertainty,
    sites: DMatrixView<'_, f64>,
    site_covariance: Option<&DMatrix<f64>>,
    weights: Option<&[StrictlyPositiveFinite]>,
) -> Result<Prediction<f64>, NEVec<EstimationError>>
where
    M: Model,
{
    let dimensions = sites.nrows();
    iter::chain(
        uncertainty.refused(sites.ncols(), weights),
        sites.iter().positions(|coordinate| !coordinate.is_finite()).map(|entry| {
            let (dimension, point) = sites.vector_to_matrix_index(entry);
            Err(AnalysisError::Site { dimension, point, placement: Placement::Unrepresentable }.into())
        }),
    )
    .chain(iter::once(site_covariance.map_or(Ok(()), |covariance| {
        (covariance.shape() == (dimensions, dimensions)).ok_or(AnalysisError::Shape { input: Input::Covariance, expected: dimensions, found: covariance.nrows() }.into())
    })))
    .collect::<Validated<(), _>>()
    .ok()?;
    let fixed_parameters = site_covariance.map(|_| uncertainty.parameters.map(DualDVec64::from_re));
    let (mean, variance): (Vec<_>, Vec<_>) = sites
        .par_column_iter()
        .enumerate()
        .map(|(point, site)| {
            let fixed_site = site.map(DualDVec64::from_re);
            let (value, slope) = gradient(|parameters: DVector<DualDVec64>| model.evaluate(fixed_site.as_view(), parameters.as_view()), &uncertainty.parameters);
            let propagated = site_covariance.zip(fixed_parameters.as_ref()).map_or_default(|(covariance, parameters)| {
                let (_, tilt) = gradient(|coordinates: DVector<DualDVec64>| model.evaluate(coordinates.as_view(), parameters.as_view()), &site.into_owned());
                tilt.dot(&(covariance * &tilt))
            });
            iter::once(value.is_finite().ok_or(EstimationError::Model { point }))
                .chain(slope.iter().positions(|slope| !slope.is_finite()).map(|parameter| Err(EstimationError::Design { point, parameter })))
                .collect::<Validated<(), _>>()
                .map(|()| (value, slope.dot(&(&uncertainty.covariance * &slope)) + propagated))
        })
        .collect::<Validated<(Vec<_>, Vec<_>), _>>()
        .ok()?;
    Ok(Prediction { mean: DVector::from_vec(mean), variance: DVector::from_vec(variance), noise: uncertainty.noises(weights, sites.ncols()), freedom: uncertainty.freedom })
}

pub fn observed_information<M>(model: &M, observations: &Observations, loss: Loss, estimate: &Estimate) -> Result<Uncertainty, NEVec<EstimationError>>
where M: Model {
    single_response(observations)?;
    let parameters = estimate.parameters.column(0).into_owned();
    let weights = scales(observations);
    let freedom = estimate.freedom();
    let (function, scale) = loss.function();
    let count = parameters.len();
    let (value, curvature) = izip!(observations.sites.column_iter(), observations.values.column_iter(), weights.iter()).fold(
        (0.0, DMatrix::<f64>::zeros(count, count)),
        |(value, mut curvature), (site, observed, &weight)| {
            let site = site.map(Dual2DVec64::from_re);
            let (residual, slope, bend) =
                hessian(|point: DVector<Dual2DVec64>| model.evaluate(site.as_view(), point.as_view()).mul_add(Dual2DVec64::from_re(weight), Dual2DVec64::from_re(-observed[0] * weight)), &parameters);
            let term = function.evaluate_scaled(residual, scale);
            curvature.ger(2.0 * term.second_derivative, &slope, &slope, 1.0);
            (2.0_f64.mul_add(term.value, value), curvature + bend * (2.0 * term.first_derivative))
        },
    );
    (value.is_finite() && curvature.iter().all(ComplexField::is_finite)).ok_or_else(|| EstimationError::Overflow { parameters: estimate.parameters.clone(), residual: value })?;
    let noise = value / freedom;
    let spectrum = MatRef::from_column_major_slice(curvature.as_slice(), count, count)
        .self_adjoint_eigen(Side::Lower)
        .map_err(|EvdError::NoConvergence| EstimationError::Analysis(AnalysisError::NoConvergence))?;
    let eigenvalues = DVector::from_iterator(count, spectrum.S().column_vector().iter().copied());
    let threshold = f64::EPSILON * count as f64 * eigenvalues.amax();
    let minimum = eigenvalues.min();
    (minimum >= -threshold).ok_or(EstimationError::Information { curvature: minimum })?;
    let vectors = spectrum.U();
    let eigenvectors = DMatrix::from_fn(count, count, |row, column| vectors[(row, column)]);
    let gains = eigenvalues.map(|eigenvalue| match eigenvalue.total_cmp(&threshold) {
        Ordering::Greater => 2.0 * noise / eigenvalue,
        Ordering::Less | Ordering::Equal => 0.0,
    });
    Ok(Uncertainty { parameters, covariance: eigenvectors.map_with_location(|_, column, entry| entry * gains[column]) * eigenvectors.transpose(), noise, freedom })
}
