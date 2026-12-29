use core::cell::LazyCell;
use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use basin::{ArctanLoss, CauchyLoss, ConstraintSolveError, HuberLoss, LossFunction, SoftL1Loss, SquaredLoss, TerminationReport};
use itertools::{Itertools as _, izip};
use nalgebra::{DMatrix, DVector, Dyn, MatrixView1xX, U1};
use nonempty_collections::NEVec;
use rasm_stats::Bounds;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use self::diagnostics::{Estimator, Influence, Uncertainty};
use crate::errors::RootSource;
use crate::roots::{SearchControl, minimum};
use crate::{AnalysisError, TOLERANCE};

// --- [MODULES] -------------------------------------------------------------------------

pub mod diagnostics;
mod least_squares;
pub mod nonlinear;
pub mod polynomial;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Regularization {
    Truncated,
    Tikhonov(StrictlyPositiveFinite),
    Gcv,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Loss {
    Squared,
    Huber(StrictlyPositiveFinite),
    SoftL1(StrictlyPositiveFinite),
    Cauchy(StrictlyPositiveFinite),
    Arctan(StrictlyPositiveFinite),
}

impl Loss {
    fn function(self) -> (&'static (dyn LossFunction<f64> + Sync), f64) {
        match self {
            Self::Squared => (&SquaredLoss, 1.0),
            Self::Huber(scale) => (&HuberLoss, scale.get()),
            Self::SoftL1(scale) => (&SoftL1Loss, scale.get()),
            Self::Cauchy(scale) => (&CauchyLoss, scale.get()),
            Self::Arctan(scale) => (&ArctanLoss, scale.get()),
        }
    }

    fn reweight(self, residual: f64) -> f64 {
        let (function, scale) = self.function();
        match residual {
            0.0 => 1.0,
            _ => function.evaluate_scaled(residual, scale).first_derivative.abs().sqrt() / residual.abs().sqrt(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Options {
    pub regularization: Regularization = Regularization::Truncated,
    pub loss: Loss = Loss::Squared,

    pub iterations: NonZero<usize> = NonZero::new(25).unwrap(),
    pub steps: NonZero<u64> = NonZero::new(100).unwrap(),
    pub tolerance: StrictlyPositiveFinite = TOLERANCE,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Estimate {
    pub mut(self) parameters: DMatrix<f64>,
    pub mut(self) residuals: DMatrix<f64>,

    pub mut(self) leverage: DVector<f64>,
    pub mut(self) null_space: DMatrix<f64>,
    pseudoinverse: DMatrix<f64>,
    pub mut(self) lambda: f64,
}

impl Estimate {
    #[must_use]
    pub fn freedom(&self) -> f64 { self.leverage.iter().map(|leverage| 1.0 - leverage).sum() }

    #[must_use]
    pub fn rank(&self) -> usize { self.null_space.nrows() - self.null_space.ncols() }

    pub fn influence(&self) -> Result<Vec<Influence>, NEVec<EstimationError>> {
        let (leverage, freedom) = (&self.leverage, self.freedom());
        let count = leverage.len() as f64;
        let effective = count - freedom;
        let readings = self.residuals.row_iter().enumerate().map(|(response, lack)| {
            let magnitude = lack.amax();
            let normalized = lack.transpose() / Some(magnitude).filter(|&scale| scale != 0.0).unwrap_or(1.0);
            let sum = normalized.norm_squared();
            let reduced = sum / freedom;
            let studentized = match magnitude {
                0.0 => DVector::zeros(leverage.len()),
                _ => normalized.zip_map(leverage, |entry, hat| entry / (reduced * (1.0 - hat)).sqrt()),
            };
            let cook = studentized.zip_map(leverage, |value, hat| value.powi(2) * hat / (effective * (1.0 - hat)));
            let deleted = lack.transpose().zip_map(leverage, |entry, hat| (entry / (1.0 - hat)).powi(2));
            let press = deleted.sum();
            let aicc = (magnitude > 0.0 && freedom > 1.0)
                .then(|| count.mul_add(2.0_f64.mul_add(magnitude.ln(), (sum / count).ln()), 2.0_f64.mul_add(effective, 2.0 * effective * (effective + 1.0) / (freedom - 1.0))))
                .filter(|value| value.is_finite());
            izip!(studentized.iter(), cook.iter(), deleted.iter())
                .positions(|(student, cook, deleted)| !student.is_finite() || !cook.is_finite() || !deleted.is_finite())
                .map(|point| Err(EstimationError::Influence { response, point }))
                .collect::<Validated<(), _>>()
                .map(|()| Influence { studentized, cook, press, aicc })
        });
        readings.collect::<Validated<Vec<_>, _>>().ok()
    }

    pub fn uncertainty(&self, estimator: Estimator) -> Result<Vec<Uncertainty>, NEVec<EstimationError>> {
        let (pseudoinverse, points, freedom) = (&self.pseudoinverse, self.leverage.len(), self.freedom());
        let gram = LazyCell::new(|| {
            let transposed = pseudoinverse.transpose();
            transposed.tr_mul(&transposed)
        });
        let hc3 = |factors: &DVector<f64>| {
            let influence = DMatrix::from_fn(points, pseudoinverse.nrows(), |point, parameter| pseudoinverse[(parameter, point)] * factors[point]);
            influence.tr_mul(&influence)
        };
        let bartlett = |window: usize, lack: MatrixView1xX<'_, f64, U1, Dyn>| {
            let sums = (0..pseudoinverse.nrows()).flat_map(|parameter| {
                let score = move |point| pseudoinverse[(parameter, point)] * lack[point];
                let entering = (0..points).map(score).chain(iter::repeat_n(0.0, window - 1));
                let leaving = iter::repeat_n(0.0, window).chain((0..points).map(score));
                iter::zip(entering, leaving).scan(0.0, |total, (enter, leave)| {
                    *total = (*total - leave) + enter;
                    Some(*total)
                })
            });
            let scores = DMatrix::from_iterator(points + window - 1, pseudoinverse.nrows(), sums);
            scores.tr_mul(&scores) * (points as f64 / freedom / window as f64)
        };

        let readings = self.residuals.row_iter().zip(self.parameters.column_iter()).enumerate().map(|(response, (lack, parameters))| {
            let reduced = lack.norm_squared() / freedom;
            match estimator {
                Estimator::ReducedChiSquare => Validated::Good((&*gram * reduced, reduced, freedom)),
                Estimator::Known(sigma) => {
                    let noise = sigma.get().powi(2);
                    Validated::Good((&*gram * noise, noise, f64::INFINITY))
                }
                Estimator::Hc3 => {
                    let factors = lack.transpose().zip_map(&self.leverage, |entry, leverage| entry / (1.0 - leverage));
                    factors
                        .iter()
                        .positions(|value| !value.is_finite())
                        .map(|point| Err(EstimationError::Influence { response, point }))
                        .collect::<Validated<(), _>>()
                        .map(|()| (hc3(&factors), reduced, freedom))
                }
                Estimator::NeweyWest { lags } => {
                    let window = lags.get().min(points.saturating_sub(1)) + 1;
                    Validated::Good((bartlett(window, lack), reduced, freedom))
                }
            }
            .map(|(covariance, noise, freedom)| Uncertainty { parameters: parameters.into_owned(), covariance, noise, freedom })
        });
        readings.collect::<Validated<Vec<_>, _>>().ok()
    }
}

#[derive(Debug, thiserror::Error)]
pub enum EstimationError {
    #[error("model slope at point {point} for parameter {parameter} is not finite")]
    Design { point: usize, parameter: usize },
    #[error("model output is not finite at point {point}")]
    Model { point: usize },
    #[error("fit overflows at residual sum {residual} over parameters {parameters}")]
    Overflow { parameters: DMatrix<f64>, residual: f64 },
    #[error("observed information has negative curvature {curvature}")]
    Information { curvature: f64 },
    #[error("influence of point {point} on response {response} is not finite")]
    Influence { response: usize, point: usize },
    #[error("least-squares search refused its problem")]
    Search(#[source] Box<ConstraintSolveError<Self>>),
    #[error("least-squares search stopped: {0:?}")]
    Stopped(TerminationReport<f64>),
    #[error(transparent)]
    Analysis(#[from] AnalysisError),
}

impl From<EstimationError> for NEVec<EstimationError> {
    fn from(value: EstimationError) -> Self { Self::new(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cross_validation(bracket: RangeInclusive<f64>, hooks: SearchControl<'_>, score: impl Fn(f64) -> Result<f64, AnalysisError>) -> Result<f64, AnalysisError> {
    let interval = Bounds::try_new(bracket).map_err(|source| AnalysisError::Root { bracket, source: RootSource::Bounds(source) })?;
    minimum(score, interval, as_const!(StrictlyPositiveFinite, f64::from(almost::F32_TOLERANCE)), hooks).map(|(exponent, _)| exponent)
}
