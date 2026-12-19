use core::cell::LazyCell;
use core::iter;
use core::ops::ControlFlow;
use core::range::RangeInclusive;

use basin::{ArctanLoss, CauchyLoss, HuberLoss, LossFunction, SoftL1Loss, SquaredLoss};
use faer::linalg::matmul::matmul;
use faer::linalg::solvers::Svd;
use faer::linalg::svd::SvdError;
use faer::{Accum, Mat, MatMut, MatRef, get_global_parallelism};
use itertools::Itertools as _;
use nalgebra::{DMatrix, DVector};
use num_dual::DualNum;
use rasm_stats::Bounds;
use typed_floats::as_const;

use super::{Estimate, EstimationError, Loss, Options, Regularization};
use crate::errors::{AnalysisError, RootSource};
use crate::roots::{SearchControl, minimum};

// --- [MODELS] --------------------------------------------------------------------------

pub(super) struct Solution {
    pub(super) parameters: DMatrix<f64>,
    pub(super) lambda: f64,
    pub(super) residuals: DMatrix<f64>,
    svd: Svd<f64>,
    inverse: Mat<f64>,
    factors: Vec<f64>,
}

impl Solution {
    pub(super) fn estimate(self) -> Estimate {
        let Self { parameters, lambda, residuals, svd, inverse, factors } = self;
        let rank = factors.len();
        let (left, right) = (svd.U().subcols(0, rank), svd.V());
        let mut pseudoinverse = DMatrix::zeros(right.nrows(), left.nrows());
        matmul(matrix_mut(&mut pseudoinverse), Accum::Replace, inverse.as_ref(), left.transpose(), 1.0, get_global_parallelism());
        let leverage = DVector::from_iterator(left.nrows(), left.row_iter().map(|row| iter::zip(row.iter(), &factors).map(|(&entry, factor)| entry * entry * factor).sum()));
        let null_space = DMatrix::from_fn(right.nrows(), right.ncols() - rank, |row, column| right[(row, column + rank)]);
        Estimate { parameters, residuals: residuals.transpose(), leverage, null_space, pseudoinverse, lambda }
    }
}

impl Loss {
    pub(super) fn function(self) -> (&'static (dyn LossFunction<f64> + Sync), f64) {
        match self {
            Self::Squared => (&SquaredLoss, 1.0),
            Self::Huber(scale) => (&HuberLoss, scale.get()),
            Self::SoftL1(scale) => (&SoftL1Loss, scale.get()),
            Self::Cauchy(scale) => (&CauchyLoss, scale.get()),
            Self::Arctan(scale) => (&ArctanLoss, scale.get()),
        }
    }

    pub(super) fn reweight(self, residual: f64) -> f64 {
        let (function, scale) = self.function();
        match residual {
            0.0 => 1.0,
            _ => function.evaluate_scaled(residual, scale).first_derivative.abs().sqrt() / residual.abs().sqrt(),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn refused_slopes<T>(slopes: &DMatrix<T>) -> impl Iterator<Item = Result<(), EstimationError>>
where T: DualNum<Primitive = f64> {
    slopes.iter().positions(|slope| !slope.re().is_finite()).map(|entry| {
        let (point, parameter) = slopes.vector_to_matrix_index(entry);
        Err(EstimationError::Design { point, parameter })
    })
}

pub(super) fn scaled(matrix: &DMatrix<f64>, scales: &DVector<f64>) -> DMatrix<f64> { matrix.map_with_location(|row, _, entry| entry * scales[row]) }

pub(super) fn solve(design: &DMatrix<f64>, target: &DMatrix<f64>, regularization: Regularization, solved: Option<&DVector<f64>>, hooks: SearchControl<'_>) -> Result<Solution, EstimationError> {
    let (rows, columns) = design.shape();
    let svd = MatRef::from_column_major_slice(design.as_slice(), rows, columns).thin_svd().map_err(|SvdError::NoConvergence| AnalysisError::NoConvergence)?;
    let singular = svd.S().column_vector();
    let threshold = f64::EPSILON * rows.max(columns) as f64;
    let largest = singular.iter().next().copied().unwrap_or_default();
    let rank = singular.iter().take_while(|&&value| value / largest > threshold).count();
    let left = svd.U().subcols(0, rank);
    let projected = LazyCell::new(|| left.transpose() * MatRef::from_column_major_slice(target.as_slice(), rows, target.ncols()));
    let filters = |lambda: f64| {
        let scale = lambda.sqrt();
        singular.iter().take(rank).map(move |&value| {
            let ratio = value.min(scale) / value.max(scale);
            let square = ratio.powi(2);
            let divisor = 1.0 + square;
            let dominant = divisor.recip();
            let minor = square / divisor;
            match scale.total_cmp(&value) {
                core::cmp::Ordering::Greater => (minor, dominant, (ratio / divisor) / scale),
                core::cmp::Ordering::Less | core::cmp::Ordering::Equal => (dominant, minor, dominant / value),
            }
        })
    };
    let lambda = match (regularization, rank.checked_sub(1)) {
        (Regularization::Truncated, _) | (Regularization::Gcv, None) => 0.0,
        (Regularization::Tikhonov(lambda), _) => lambda.get(),
        (Regularization::Gcv, Some(smallest)) => {
            let points = rows as f64;
            let mut unfit = target.clone();
            matmul(matrix_mut(&mut unfit), Accum::Add, left, projected.as_ref(), -1.0, get_global_parallelism());
            let remainder = unfit.norm_squared();
            let magnitudes = projected.row_iter().map(|row| row.norm_l2()).collect::<Vec<_>>();
            let gcv = |exponent: f64| {
                let (freedom, lack) = filters(exponent.exp()).zip(&magnitudes).fold(((rows - rank) as f64, remainder), |(freedom, lack), ((_, fraction, _), magnitude)| {
                    let residual = fraction * magnitude;
                    (freedom + fraction, residual.mul_add(residual, lack))
                });
                let freedom = freedom.max(f64::EPSILON * points);
                Ok((lack / freedom) * (points / freedom))
            };
            let clamp = |value: f64| value.clamp(f64::from_bits(1).ln(), f64::MAX.ln());
            let start = clamp(2.0_f64.mul_add(singular[smallest].ln(), f64::EPSILON.ln()));
            let last = clamp(2.0 * largest.ln());
            let bracket = RangeInclusive { start, last };
            match bracket {
                bracket if start < last => {
                    let interval = Bounds::try_new(bracket).map_err(|source| AnalysisError::Root { bracket, source: RootSource::Bounds(source) })?;
                    minimum(gcv, interval, as_const!(StrictlyPositiveFinite, f64::from(almost::F32_TOLERANCE)), hooks)?.0.exp().min(f64::MAX)
                }
                _ => start.exp().min(f64::MAX),
            }
        }
    };
    let (factors, gains): (Vec<_>, Vec<_>) = filters(lambda).map(|(factor, _, gain)| (factor, gain)).unzip();
    let right = svd.V();
    let inverse = Mat::from_fn(columns, rank, |row, column| right[(row, column)] * gains[column]);
    let (parameters, residuals) = solved.map_or_else(
        || {
            let mut parameters = DMatrix::zeros(columns, target.ncols());
            matmul(matrix_mut(&mut parameters), Accum::Replace, inverse.as_ref(), projected.as_ref(), 1.0, get_global_parallelism());
            let mut residuals = target.clone();
            residuals.gemm(-1.0, design, &parameters, 1.0);
            (parameters, residuals)
        },
        |point| (DMatrix::from_column_slice(point.len(), 1, point.as_slice()), target.clone()),
    );
    drop(projected);
    let residual = residuals.norm_squared();
    (residual.is_finite() && parameters.iter().all(|entry| entry.is_finite())).ok_or_else(|| EstimationError::Overflow { parameters: parameters.clone(), residual })?;
    Ok(Solution { parameters, lambda, residuals, svd, inverse, factors })
}

pub(super) fn robust(design: &DMatrix<f64>, target: &DMatrix<f64>, options: Options, hooks: SearchControl<'_>) -> Result<Solution, EstimationError> {
    let first = solve(design, target, options.regularization, None, hooks)?;
    match options.loss {
        Loss::Squared => Ok(first),
        Loss::Huber(_) | Loss::SoftL1(_) | Loss::Cauchy(_) | Loss::Arctan(_) => {
            let mut lack = target.clone();
            let mut weighted_design = design.clone();
            let mut weighted_target = target.clone();
            (1..options.iterations.get())
                .try_fold(first, |current, _| {
                    lack.copy_from(target);
                    lack.gemm(-1.0, design, &current.parameters, 1.0);
                    let weights = DVector::from_iterator(lack.nrows(), lack.row_iter().map(|row| options.loss.reweight(row.norm())));
                    iter::zip(weighted_design.iter_mut().chain(weighted_target.iter_mut()), design.iter().chain(target.iter()).zip(weights.iter().cycle()))
                        .for_each(|(entry, (input, weight))| *entry = input * weight);
                    match solve(&weighted_design, &weighted_target, options.regularization, None, hooks) {
                        Err(error) => ControlFlow::Break(Err(error)),
                        Ok(next) if (&next.parameters - &current.parameters).norm() <= options.tolerance.get() * next.parameters.norm() => ControlFlow::Break(Ok(next)),
                        Ok(next) => ControlFlow::Continue(next),
                    }
                })
                .map_continue(Ok)
                .into_value()
        }
    }
}

fn matrix_mut(matrix: &mut DMatrix<f64>) -> MatMut<'_, f64> {
    let (rows, columns) = matrix.shape();
    MatMut::from_column_major_slice_mut(matrix.as_mut_slice(), rows, columns)
}
