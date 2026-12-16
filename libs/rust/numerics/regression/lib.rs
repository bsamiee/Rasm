#![feature(cmp_minmax, const_convert, const_trait_impl, control_flow_into_value, default_field_values, mut_restriction)]

use core::cell::LazyCell;
use core::num::NonZero;
use core::ops::ControlFlow;
use core::range::RangeInclusive;
use core::{cmp, iter};

use basin::{
    ArctanLoss, BoundedFiniteDiff, BoxBounds, CauchyLoss, ConstraintDescription, ConstraintSet, ConstraintSolveError, Constraints, Executor, HuberLoss, Jacobian, LossFunction, Method, Residual,
    RobustLeastSquares, SoftL1Loss, SquaredLoss, TerminationReport, TrustRegionReflective,
};
use faer::linalg::evd::EvdError;
use faer::linalg::svd::SvdError;
use faer::{MatRef, Side};
use itertools::{Itertools as _, izip};
use nalgebra::{DMatrix, DMatrixView, DVector, DVectorView};
use nonempty_collections::{NEBTreeMap, NEVec};
use num_dual::{Dual2DVec64, DualDVec64, DualNum, gradient, hessian, jacobian};
use rasm_numerical_analysis::roots::minimum;
use rasm_numerical_analysis::{AnalysisError, Input, Observations, Placement, Polynomial, Prediction, RootSource, design};
use rasm_stats::{Bounds, OpenUnitInterval};
use rayon::iter::{Either, IndexedParallelIterator as _, ParallelIterator as _};
use serde::{Deserialize, Serialize};
use statrs::distribution::{ContinuousCDF as _, Normal, StudentsT, StudentsTError};
use statrs::function::factorial::binomial;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Model: Sync {
    fn evaluate<D>(&self, site: DVectorView<'_, D>, parameters: DVectorView<'_, D>) -> D
    where D: DualNum<Primitive = f64>;
}

pub trait Separable: Sync {
    fn terms(&self) -> usize;

    fn basis<D>(&self, site: DVectorView<'_, D>, shape: DVectorView<'_, D>, term: usize) -> D
    where D: DualNum<Primitive = f64>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Regularization {
    Truncated,
    Tikhonov(StrictlyPositiveFinite),
    Gcv,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Estimator {
    ReducedChiSquare,
    Known(StrictlyPositiveFinite),
    Hc3,
    NeweyWest { lags: NonZero<usize> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Loss {
    Squared,
    Huber(StrictlyPositiveFinite),
    SoftL1(StrictlyPositiveFinite),
    Cauchy(StrictlyPositiveFinite),
    Arctan(StrictlyPositiveFinite),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Band {
    Confidence,
    Prediction,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Options {
    pub regularization: Regularization = Regularization::Truncated,
    pub loss: Loss = Loss::Squared,
    pub iterations: NonZero<usize> = NonZero::new(25).unwrap(),
    pub steps: NonZero<u64> = NonZero::new(100).unwrap(),
    pub tolerance: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, almost::F64_TOLERANCE),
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
    pub fn rank(&self) -> usize { self.null_space.nrows() - self.null_space.ncols() }

    #[must_use]
    pub fn freedom(&self) -> f64 { self.leverage.len() as f64 - self.leverage.sum() }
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

#[derive(Debug, Clone, PartialEq)]
pub struct Minimum {
    pub point: DVector<f64>,
    pub cost: f64,
    pub report: TerminationReport<f64>,
}

#[derive(Debug)]
pub struct Fit {
    pub estimate: Estimate,
    pub active: Vec<usize>,
    pub minima: NEVec<Minimum>,
    pub failures: Vec<RegressionError>,
}

struct Spectrum {
    left: DMatrix<f64>,
    right: DMatrix<f64>,
    rank: usize,
    singular: DVector<f64>,
}

struct Profile<'call, S> {
    separable: &'call S,
    coefficients: &'call DVector<f64>,
}

impl<S> Model for Profile<'_, S>
where S: Separable
{
    fn evaluate<D>(&self, site: DVectorView<'_, D>, parameters: DVectorView<'_, D>) -> D
    where D: DualNum<Primitive = f64> {
        self.coefficients.iter().enumerate().fold(D::from(0.0), |total, (term, &coefficient)| self.separable.basis(site.as_view(), parameters.as_view(), term).mul_add(D::from(coefficient), total))
    }
}

struct Joint<'call, S> {
    separable: &'call S,
    shapes: usize,
}

impl<S> Model for Joint<'_, S>
where S: Separable
{
    fn evaluate<D>(&self, site: DVectorView<'_, D>, parameters: DVectorView<'_, D>) -> D
    where D: DualNum<Primitive = f64> {
        let shape = parameters.rows(0, self.shapes);
        parameters.iter().skip(self.shapes).enumerate().fold(D::from(0.0), |total, (term, coefficient)| self.separable.basis(site.as_view(), shape.as_view(), term).mul_add(coefficient.clone(), total))
    }
}

struct Search<R, J> {
    residual: R,
    jacobian: J,
    lower: DVector<f64>,
    upper: DVector<f64>,
}

impl<R, J> Residual for Search<R, J>
where R: Fn(&DVector<f64>) -> Result<DVector<f64>, RegressionError>
{
    type Param = DVector<f64>;
    type Output = DVector<f64>;
    type Error = RegressionError;

    fn residual(&self, param: &DVector<f64>) -> Result<DVector<f64>, RegressionError> { (self.residual)(param) }
}

impl<R, J> Jacobian for Search<R, J>
where
    R: Fn(&DVector<f64>) -> Result<DVector<f64>, RegressionError>,
    J: Fn(&DVector<f64>) -> Result<DMatrix<f64>, RegressionError>,
{
    type Jacobian = DMatrix<f64>;

    fn jacobian(&self, param: &DVector<f64>) -> Result<DMatrix<f64>, RegressionError> { (self.jacobian)(param) }
}

impl<R, J> Constraints for Search<R, J> {
    type Set = ConstraintSet<BoxBounds<DVector<f64>>>;

    fn constraints(&self) -> <Self::Set as ConstraintDescription>::Borrowed<'_> { ConstraintSet::new().with_bounds(BoxBounds::new(Some(&self.lower), Some(&self.upper))) }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum RegressionError {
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
    #[error(transparent)]
    Analysis(#[from] AnalysisError),
}

impl From<RegressionError> for NEVec<RegressionError> {
    fn from(value: RegressionError) -> Self { Self::new(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECOMPOSITION]

fn single_response(observations: &Observations) -> Result<(), RegressionError> {
    let found = observations.values.nrows();
    (found == 1).ok_or(AnalysisError::Shape { input: Input::Responses, expected: 1, found }.into())
}

fn refused_slopes<T>(slopes: &DMatrix<T>) -> impl Iterator<Item = Result<(), RegressionError>>
where T: DualNum<Primitive = f64> {
    slopes.iter().positions(|slope| !slope.re().is_finite()).map(|entry| {
        let (point, parameter) = slopes.vector_to_matrix_index(entry);
        Err(RegressionError::Design { point, parameter })
    })
}

fn scales(observations: &Observations) -> DVector<f64> { observations.weights.map(f64::sqrt) }

fn scaled(matrix: &DMatrix<f64>, scales: &DVector<f64>) -> DMatrix<f64> {
    DMatrix::from_iterator(matrix.nrows(), matrix.ncols(), iter::zip(matrix.iter(), scales.iter().cycle()).map(|(entry, scale)| entry * scale))
}

fn estimate(
    design: &DMatrix<f64>,
    target: &DMatrix<f64>,
    regularization: Regularization,
    solved: Option<&DVector<f64>>,
    hooks: (Option<&basin::CancellationToken>, Option<&(dyn Fn() -> (Box<dyn FnMut(&basin::PointState<f64>, &basin::Brent, basin::ObservationEvent<'_>)>, basin::ObserverMode) + Sync)>),
) -> Result<Estimate, RegressionError> {
    let spectrum = {
        let (rows, columns) = design.shape();
        let svd = MatRef::from_column_major_slice(design.as_slice(), rows, columns).thin_svd().map_err(|SvdError::NoConvergence| AnalysisError::NoConvergence)?;
        let (left, right) = (svd.U(), svd.V());
        let [shorter, longer] = cmp::minmax(rows, columns);
        let singular = DVector::from_iterator(shorter, svd.S().column_vector().iter().copied());
        let threshold = f64::EPSILON * longer as f64 * singular.amax();
        Spectrum {
            left: DMatrix::from_fn(rows, singular.len(), |row, column| left[(row, column)]),
            right: DMatrix::from_fn(columns, singular.len(), |row, column| right[(row, column)]),
            rank: singular.iter().filter(|&&value| value > threshold).count(),
            singular,
        }
    };
    let filters = |lambda: f64| {
        let scale = lambda.sqrt();
        spectrum.singular.iter().enumerate().map(move |(index, &value)| {
            if index >= spectrum.rank {
                (0.0, 0.0)
            } else if scale <= value {
                let ratio = scale / value;
                let factor = ratio.mul_add(ratio, 1.0).recip();
                (factor, factor / value)
            } else {
                let ratio = value / scale;
                let square = ratio.powi(2);
                let divisor = 1.0 + square;
                (square / divisor, (ratio / divisor) / scale)
            }
        })
    };
    let projected = spectrum.left.tr_mul(target);
    let remainder = (target.norm_squared() - projected.norm_squared()).max(0.0);
    let lambda = match (regularization, spectrum.rank.checked_sub(1).and_then(|last| spectrum.singular.get(last).copied())) {
        (Regularization::Truncated, _) | (Regularization::Gcv, None) => Ok(0.0),
        (Regularization::Tikhonov(lambda), _) => Ok(lambda.get()),
        (Regularization::Gcv, Some(lowest)) => {
            let points = spectrum.left.nrows() as f64;
            let energies = projected.row_iter().map(|row| row.norm_squared()).collect::<Vec<_>>();
            let gcv = |exponent: f64| {
                let (trace, lack) =
                    iter::zip(filters(exponent.exp()), &energies).fold((0.0, 0.0), |(trace, lack), ((factor, _), &energy)| (trace + factor, (1.0 - factor).powi(2).mul_add(energy, lack)));
                Ok(points * (lack + remainder) / (points - trace).max(f64::EPSILON * points).powi(2))
            };
            let bracket = RangeInclusive { start: 2.0_f64.mul_add(lowest.ln(), f64::EPSILON.ln()), last: 2.0 * spectrum.singular.amax().ln() };
            let tolerance = as_const!(StrictlyPositiveFinite, f64::from(almost::F32_TOLERANCE));
            Bounds::try_new(bracket)
                .map_err(|source| AnalysisError::Root { bracket, source: RootSource::Bounds(source) })
                .and_then(|interval| minimum(gcv, interval, tolerance, hooks))
                .map(|(exponent, _)| exponent.exp())
        }
    }?;
    let (factors, gains): (Vec<_>, Vec<_>) = filters(lambda).unzip();
    let (factors, gains) = (DVector::from_vec(factors), DVector::from_vec(gains));
    let pseudoinverse = spectrum.right.map_with_location(|_, column, value| value * gains[column]) * spectrum.left.transpose();
    let (parameters, residuals) = solved.map_or_else(
        || {
            let parameters = &pseudoinverse * target;
            let residuals = target - design * &parameters;
            (parameters, residuals)
        },
        |point| (DMatrix::from_column_slice(point.len(), 1, point.as_slice()), target.clone()),
    );
    let residual = residuals.norm_squared();
    (residual.is_finite() && parameters.iter().all(|entry| entry.is_finite())).ok_or_else(|| RegressionError::Overflow { parameters: parameters.clone(), residual })?;
    Ok(Estimate {
        parameters,
        residuals: residuals.transpose(),
        leverage: spectrum.left.map(|entry| entry * entry) * &factors,
        null_space: spectrum.right.columns(spectrum.rank, spectrum.singular.len() - spectrum.rank).into_owned(),
        pseudoinverse,
        lambda,
    })
}

// --- [LOSS]

fn rho(loss: Loss) -> (&'static (dyn LossFunction<f64> + Sync), f64) {
    match loss {
        Loss::Squared => (&SquaredLoss, 1.0),
        Loss::Huber(scale) => (&HuberLoss, scale.get()),
        Loss::SoftL1(scale) => (&SoftL1Loss, scale.get()),
        Loss::Cauchy(scale) => (&CauchyLoss, scale.get()),
        Loss::Arctan(scale) => (&ArctanLoss, scale.get()),
    }
}

fn reweight(loss: Loss, residual: f64) -> f64 {
    let (function, scale) = rho(loss);
    function.evaluate((residual / scale).powi(2)).first_derivative.sqrt()
}

fn robust(
    design: &DMatrix<f64>,
    target: &DMatrix<f64>,
    options: Options,
    hooks: (Option<&basin::CancellationToken>, Option<&(dyn Fn() -> (Box<dyn FnMut(&basin::PointState<f64>, &basin::Brent, basin::ObservationEvent<'_>)>, basin::ObserverMode) + Sync)>),
) -> Result<Estimate, RegressionError> {
    let first = estimate(design, target, options.regularization, None, hooks)?;
    match options.loss {
        Loss::Squared => Ok(first),
        Loss::Huber(_) | Loss::SoftL1(_) | Loss::Cauchy(_) | Loss::Arctan(_) => (1..options.iterations.get())
            .try_fold(first, |current, _| {
                let lack = target - design * &current.parameters;
                let reweights = DVector::from_iterator(lack.nrows(), lack.row_iter().map(|row| reweight(options.loss, row.norm())));
                match estimate(&scaled(design, &reweights), &scaled(target, &reweights), options.regularization, None, hooks) {
                    Err(error) => ControlFlow::Break(Err(error)),
                    Ok(next) if (&next.parameters - &current.parameters).norm() <= options.tolerance.get() * next.parameters.norm() => ControlFlow::Break(Ok(next)),
                    Ok(next) => ControlFlow::Continue(next),
                }
            })
            .map_continue(Ok)
            .into_value(),
    }
}

// --- [POLYNOMIALS]

#[must_use]
pub fn total_degree(dimensions: usize, degree: u8) -> DMatrix<u8> {
    let monomials = (0..=dimensions).combinations_with_replacement(usize::from(degree));
    let terms = monomials.size_hint().0;
    DMatrix::from_iterator(dimensions, terms, monomials.flat_map(|monomial| (1..=dimensions).map(move |symbol| monomial.iter().filter(|&&index| index == symbol).fold(0_u8, |count, _| count + 1))))
}

pub fn fit(
    observations: &Observations,
    exponents: DMatrix<u8>,
    options: Options,
    hooks: (Option<&basin::CancellationToken>, Option<&(dyn Fn() -> (Box<dyn FnMut(&basin::PointState<f64>, &basin::Brent, basin::ObservationEvent<'_>)>, basin::ObserverMode) + Sync)>),
) -> Result<(Polynomial, Estimate), NEVec<RegressionError>> {
    let Observations { sites, values, .. } = observations;
    let (dimensions, points) = sites.shape();
    let terms = exponents.ncols();
    [(exponents.nrows() == dimensions).ok_or(AnalysisError::Shape { input: Input::Exponents, expected: dimensions, found: exponents.nrows() }), observations.determines(terms)]
        .into_iter()
        .map(|check| check.map_err(RegressionError::from))
        .collect::<Validated<(), _>>()
        .ok()?;
    let centred = exponents.column_iter().all(|term| {
        term.iter().positions(|&exponent| exponent > 0).all(|lowered| {
            exponents
                .column_iter()
                .any(|other| iter::zip(other.iter(), term.iter()).enumerate().all(|(dimension, (&held, &exponent))| u16::from(held) + u16::from(dimension == lowered) == u16::from(exponent)))
        })
    });
    let offsets = DVector::from_iterator(dimensions, sites.row_iter().map(|coordinates| if centred { f64::midpoint(coordinates.min(), coordinates.max()) } else { 0.0 }));
    let spans = DVector::from_iterator(
        dimensions,
        sites.row_iter().map(|coordinates| {
            let span = if centred { coordinates.max() / 2.0 - coordinates.min() / 2.0 } else { coordinates.amax() };
            if span > 0.0 { span } else { 1.0 }
        }),
    );
    let weights = scales(observations);
    let conditioned = design(
        &exponents,
        &DMatrix::from_iterator(dimensions, points, iter::zip(sites.iter(), iter::zip(offsets.iter(), spans.iter()).cycle()).map(|(coordinate, (offset, span))| (coordinate - offset) / span))
            .as_view(),
    );
    let solved = robust(&scaled(&conditioned, &weights), &scaled(&values.transpose(), &weights), options, hooks)?;
    let raw = DMatrix::from_fn(terms, terms, |lower, upper| {
        izip!(exponents.column(lower).iter(), exponents.column(upper).iter(), offsets.iter(), spans.iter())
            .map(|(&held, &exponent, &offset, &span)| {
                exponent.checked_sub(held).map_or_default(|rest| binomial(u64::from(exponent), u64::from(held)) * (-offset / span).powi(i32::from(rest)) * span.recip().powi(i32::from(held)))
            })
            .product::<f64>()
    });
    let null_space = &raw * &solved.null_space;
    (raw.iter().chain(null_space.iter()).all(|entry| entry.is_finite()))
        .ok_or_else(|| RegressionError::Overflow { parameters: &raw * &solved.parameters, residual: solved.residuals.norm_squared() })?;
    let null_space = if null_space.ncols() == 0 { null_space } else { null_space.qr().q() };
    let transform = if null_space.ncols() == 0 || solved.lambda > 0.0 { raw } else { &raw - &null_space * null_space.tr_mul(&raw) };
    let parameters = &transform * &solved.parameters;
    let pseudoinverse = &transform * &solved.pseudoinverse;
    (parameters.iter().chain(pseudoinverse.iter()).chain(null_space.iter()).all(|entry| entry.is_finite()))
        .ok_or_else(|| RegressionError::Overflow { parameters: parameters.clone(), residual: solved.residuals.norm_squared() })?;
    Ok((Polynomial { exponents, coefficients: parameters.clone() }, Estimate { parameters, null_space, pseudoinverse, ..solved }))
}

fn terms<T>(exponents: &DMatrix<u8>, sites: &DMatrix<T>, refusals: impl IntoIterator<Item = Result<(), RegressionError>>) -> Result<DMatrix<T>, NEVec<RegressionError>>
where T: DualNum<Primitive = f64> {
    iter::once((sites.nrows() == exponents.nrows()).ok_or(AnalysisError::Shape { input: Input::Sites, expected: exponents.nrows(), found: sites.nrows() }.into()))
        .chain(refusals)
        .collect::<Validated<(), _>>()
        .ok()?;
    let terms = design(exponents, &sites.as_view());
    refused_slopes(&terms).collect::<Validated<(), _>>().ok()?;
    Ok(terms)
}

pub fn evaluate<T>(polynomial: &Polynomial, sites: &DMatrix<T>) -> Result<DMatrix<T>, NEVec<RegressionError>>
where T: DualNum<Primitive = f64> {
    let Polynomial { exponents, coefficients } = polynomial;
    let refusals = iter::once((coefficients.nrows() == exponents.ncols()).ok_or(AnalysisError::Shape { input: Input::Coefficients, expected: exponents.ncols(), found: coefficients.nrows() }.into()))
        .chain(coefficients.iter().positions(|coefficient| !coefficient.is_finite()).map(|entry| {
            let (term, response) = coefficients.vector_to_matrix_index(entry);
            Err(AnalysisError::Value { index: vec![term, response] }.into())
        }));
    terms(exponents, sites, refusals).map(|terms| (&terms * coefficients.map(T::from)).transpose())
}

fn refused_reading(uncertainty: &Uncertainty, points: usize, weights: Option<&[StrictlyPositiveFinite]>) -> [Result<(), RegressionError>; 2] {
    let parameters = uncertainty.parameters.len();
    [
        (uncertainty.covariance.shape() == (parameters, parameters)).ok_or(AnalysisError::Shape { input: Input::Covariance, expected: parameters, found: uncertainty.covariance.nrows() }.into()),
        weights.map_or(Ok(()), |weights| (weights.len() == points).ok_or(AnalysisError::Shape { input: Input::Weights, expected: points, found: weights.len() }.into())),
    ]
}

fn noises(noise: f64, weights: Option<&[StrictlyPositiveFinite]>, points: usize) -> DVector<f64> { DVector::from_fn(points, |point, _| weights.map_or(noise, |weights| noise / weights[point].get())) }

pub fn predict<T>(polynomial: &Polynomial, uncertainty: &Uncertainty, sites: &DMatrix<T>, weights: Option<&[StrictlyPositiveFinite]>) -> Result<Prediction<T>, NEVec<RegressionError>>
where T: DualNum<Primitive = f64> {
    let parameters = polynomial.exponents.ncols();
    let refusals =
        iter::once((uncertainty.parameters.len() == parameters).ok_or(AnalysisError::Shape { input: Input::Coefficients, expected: parameters, found: uncertainty.parameters.len() }.into()))
            .chain(refused_reading(uncertainty, sites.ncols(), weights));
    let terms = terms(&polynomial.exponents, sites, refusals)?;
    Ok(Prediction {
        mean: &terms * uncertainty.parameters.map(T::from),
        variance: (&terms * uncertainty.covariance.map(T::from)).component_mul(&terms).column_sum(),
        noise: noises(uncertainty.noise, weights, sites.ncols()).map(T::from),
        freedom: uncertainty.freedom,
    })
}

// --- [NONLINEAR]

fn residuals<'call, M, D>(model: &'call M, observations: &'call Observations, scales: &'call DVector<f64>, parameters: DVectorView<'call, D>) -> impl ExactSizeIterator<Item = D>
where
    M: Model,
    D: DualNum<Primitive = f64>,
{
    izip!(observations.sites.column_iter(), observations.values.column_iter(), scales.iter())
        .map(move |(site, value, &scale)| model.evaluate(site.map(D::from).as_view(), parameters.as_view()).mul_add(D::from(scale), D::from(-value[0] * scale)))
}

fn finite_residuals<M>(model: &M, observations: &Observations, scales: &DVector<f64>, point: &DVector<f64>) -> Result<DVector<f64>, RegressionError>
where M: Model {
    let values = DVector::from_iterator(scales.len(), residuals(model, observations, scales, point.as_view()));
    values.iter().position(|residual| !residual.is_finite()).map_or(Ok(values), |index| Err(RegressionError::Model { point: index }))
}

fn minima<K, R, J>(space: &NEBTreeMap<K, Bounds>, starts: DMatrixView<'_, f64>, options: Options, residual: &R, jacobian: &J) -> Result<(NEVec<Minimum>, Vec<RegressionError>), NEVec<RegressionError>>
where
    K: Sync,
    R: Fn(&DVector<f64>) -> Result<DVector<f64>, RegressionError> + Sync,
    J: Fn(&DVector<f64>) -> Result<DMatrix<f64>, RegressionError> + Sync,
{
    let dimensions = space.len().get();
    iter::once((starts.nrows() == dimensions).ok_or(AnalysisError::Shape { input: Input::Starts, expected: dimensions, found: starts.nrows() }))
        .chain(starts.column_iter().flat_map(|start| {
            iter::zip(start, space.values()).enumerate().filter(|(_, (at, bounds))| !bounds.contains(*at)).map(|(dimension, (&at, _))| Err(AnalysisError::Outside { dimension, at }))
        }))
        .map(|check| check.map_err(RegressionError::from))
        .collect::<Validated<(), _>>()
        .ok()?;
    let ends = |end: fn(&Bounds) -> f64| DVector::from_iterator(dimensions, space.values().into_iter().map(end));
    let (lower, upper) = (ends(|bounds| bounds.start), ends(|bounds| bounds.last));
    let (function, scale) = rho(options.loss);
    let (failed, solved): (Vec<_>, Vec<_>) = starts
        .par_column_iter()
        .map(|start| {
            let search = Search { residual, jacobian, lower: lower.clone(), upper: upper.clone() };
            Executor::from_start(
                RobustLeastSquares::new(search, function).with_scale(scale),
                TrustRegionReflective::new().with_relative_cost_change_tolerance(options.tolerance.get()),
                start.into_owned(),
            )
            .max_iter(options.steps.get())
            .run()
            .map_err(|failure| match failure {
                ConstraintSolveError::Evaluation(error) => error,
                source => RegressionError::Search(Box::new(source)),
            })
            .and_then(|result| {
                let (point, cost) = result.state.best().map(|(param, cost)| (param.clone(), cost)).ok_or(AnalysisError::NoConvergence)?;
                Ok(Minimum { point, cost, report: result.report })
            })
        })
        .partition_map(Either::from);
    let resolution = options.tolerance.get();
    let near = |left: &Minimum, right: &Minimum| {
        izip!(left.point.iter(), right.point.iter(), space.values()).all(|(first, second, bounds)| (first - second).abs() <= resolution * (bounds.last - bounds.start))
    };
    let distinct = solved.into_iter().sorted_by(|left, right| left.cost.total_cmp(&right.cost)).fold(Vec::<Minimum>::new(), |mut kept, solution| {
        kept.extend(Some(solution).filter(|candidate| !kept.iter().any(|held| near(held, candidate))));
        kept
    });
    match NEVec::try_from_vec(distinct) {
        Some(distinct) => Ok((distinct, failed)),
        None => Err(NEVec::try_from_vec(failed).unwrap_or_else(|| RegressionError::from(AnalysisError::Shape { input: Input::Starts, expected: 1, found: 0 }).into())),
    }
}

fn linearized<M>(
    model: &M,
    observations: &Observations,
    scales: &DVector<f64>,
    options: Options,
    point: &DVector<f64>,
    hooks: (Option<&basin::CancellationToken>, Option<&(dyn Fn() -> (Box<dyn FnMut(&basin::PointState<f64>, &basin::Brent, basin::ObservationEvent<'_>)>, basin::ObserverMode) + Sync)>),
) -> Result<Estimate, NEVec<RegressionError>>
where
    M: Model,
{
    let (weighted, slopes) = jacobian(|parameters: DVector<DualDVec64>| DVector::from_iterator(scales.len(), residuals(model, observations, scales, parameters.as_view())), point);
    weighted.iter().positions(|residual| !residual.is_finite()).map(|index| Err(RegressionError::Model { point: index })).chain(refused_slopes(&slopes)).collect::<Validated<(), _>>().ok()?;
    let reweights = weighted.map(|residual| reweight(options.loss, residual));
    let target = DMatrix::from_iterator(weighted.len(), 1, weighted.iter().map(|residual| -residual));
    estimate(&scaled(&slopes, &reweights), &scaled(&target, &reweights), options.regularization, Some(point), hooks).map_err(NEVec::from)
}

fn active<K>(space: &NEBTreeMap<K, Bounds>, point: &DVector<f64>) -> Vec<usize> {
    iter::zip(point.iter(), space.values()).positions(|(&value, bounds)| almost::equal(value, bounds.start) || almost::equal(value, bounds.last)).collect()
}

pub fn least_squares<K, M>(
    model: &M,
    observations: &Observations,
    space: &NEBTreeMap<K, Bounds>,
    starts: DMatrixView<'_, f64>,
    options: Options,
    hooks: (Option<&basin::CancellationToken>, Option<&(dyn Fn() -> (Box<dyn FnMut(&basin::PointState<f64>, &basin::Brent, basin::ObservationEvent<'_>)>, basin::ObserverMode) + Sync)>),
) -> Result<Fit, NEVec<RegressionError>>
where
    K: Sync,
    M: Model,
{
    [single_response(observations), observations.determines(space.len().get()).map_err(RegressionError::from)].into_iter().collect::<Validated<(), _>>().ok()?;
    let scales = scales(observations);
    let (distinct, failures) = minima(space, starts, options, &|point: &DVector<f64>| finite_residuals(model, observations, &scales, point), &|point: &DVector<f64>| {
        let (_, slopes) = jacobian(|parameters: DVector<DualDVec64>| DVector::from_iterator(scales.len(), residuals(model, observations, &scales, parameters.as_view())), point);
        refused_slopes(&slopes).next().transpose()?;
        Ok(slopes)
    })?;
    let point = &distinct.first().point;
    Ok(Fit { estimate: linearized(model, observations, &scales, options, point, hooks)?, active: active(space, point), minima: distinct, failures })
}

pub fn separable<K, S>(
    model: &S,
    observations: &Observations,
    space: &NEBTreeMap<K, Bounds>,
    starts: DMatrixView<'_, f64>,
    options: Options,
    hooks: (Option<&basin::CancellationToken>, Option<&(dyn Fn() -> (Box<dyn FnMut(&basin::PointState<f64>, &basin::Brent, basin::ObservationEvent<'_>)>, basin::ObserverMode) + Sync)>),
) -> Result<Fit, NEVec<RegressionError>>
where
    K: Sync,
    S: Separable,
{
    let (shapes, points) = (space.len().get(), observations.sites.ncols());
    [single_response(observations), observations.determines(shapes.saturating_add(model.terms())).map_err(RegressionError::from)].into_iter().collect::<Validated<(), _>>().ok()?;
    let scales = scales(observations);
    let target = scaled(&observations.values.transpose(), &scales);
    let projected = |shape: DVectorView<'_, f64>| -> Result<(DVector<f64>, f64), RegressionError> {
        let basis = DMatrix::from_fn(points, model.terms(), |point, term| model.basis(observations.sites.column(point), shape.as_view(), term) * scales[point]);
        refused_slopes(&basis).next().transpose()?;
        robust(&basis, &target, options, hooks).map(|solved| (solved.parameters.column(0).into_owned(), solved.lambda))
    };
    let (function, scale) = rho(options.loss);
    let rooted = |residual: f64| residual.signum() * (2.0 * function.evaluate_scaled(residual, scale).value).sqrt();
    let residual = |shape: &DVector<f64>| {
        projected(shape.as_view()).and_then(|(coefficients, lambda)| {
            finite_residuals(&Profile { separable: model, coefficients: &coefficients }, observations, &scales, shape)
                .map(|fitted| DVector::from_iterator(points + coefficients.len(), fitted.iter().copied().map(rooted).chain(coefficients.iter().map(|coefficient| lambda.sqrt() * coefficient))))
        })
    };
    let ends = |end: fn(&Bounds) -> f64| DVector::from_iterator(shapes, space.values().into_iter().map(end));
    let (lower, upper) = (ends(|bounds| bounds.start), ends(|bounds| bounds.last));
    let profile = BoundedFiniteDiff::new(Search { residual: &residual, jacobian: (), lower: lower.clone(), upper: upper.clone() }, lower, upper).jacobian_method(Method::Central);
    let jacobian = |shape: &DVector<f64>| {
        let derivatives = profile.jacobian(shape)?;
        refused_slopes(&derivatives).next().transpose()?;
        Ok(derivatives)
    };
    let (distinct, failures) = minima(space, starts, Options { loss: Loss::Squared, ..options }, &residual, &jacobian)?;
    let shape = &distinct.first().point;
    let (coefficients, _) = projected(shape.as_view())?;
    let joint = DVector::from_iterator(shapes + coefficients.len(), iter::chain(shape.iter(), coefficients.iter()).copied());
    Ok(Fit { estimate: linearized(&Joint { separable: model, shapes }, observations, &scales, options, &joint, hooks)?, active: active(space, shape), minima: distinct, failures })
}

pub fn propagate<M>(
    model: &M,
    uncertainty: &Uncertainty,
    sites: DMatrixView<'_, f64>,
    site_covariance: Option<&DMatrix<f64>>,
    weights: Option<&[StrictlyPositiveFinite]>,
) -> Result<Prediction<f64>, NEVec<RegressionError>>
where
    M: Model,
{
    let dimensions = sites.nrows();
    iter::chain(
        refused_reading(uncertainty, sites.ncols(), weights),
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
    let (mean, variance): (Vec<_>, Vec<_>) = sites
        .par_column_iter()
        .enumerate()
        .map(|(point, site)| {
            let (value, slope) = gradient(|parameters: DVector<DualDVec64>| model.evaluate(site.map(DualDVec64::from_re).as_view(), parameters.as_view()), &uncertainty.parameters);
            let propagated = site_covariance.map_or_default(|covariance| {
                let lifted = uncertainty.parameters.map(DualDVec64::from_re);
                let (_, tilt) = gradient(|coordinates: DVector<DualDVec64>| model.evaluate(coordinates.as_view(), lifted.as_view()), &site.into_owned());
                tilt.dot(&(covariance * &tilt))
            });
            iter::once(value.is_finite().ok_or(RegressionError::Model { point }))
                .chain(slope.iter().positions(|slope| !slope.is_finite()).map(|parameter| Err(RegressionError::Design { point, parameter })))
                .collect::<Validated<(), _>>()
                .map(|()| (value, slope.dot(&(&uncertainty.covariance * &slope)) + propagated))
        })
        .collect::<Validated<(Vec<_>, Vec<_>), _>>()
        .ok()?;
    Ok(Prediction { mean: DVector::from_vec(mean), variance: DVector::from_vec(variance), noise: noises(uncertainty.noise, weights, sites.ncols()), freedom: uncertainty.freedom })
}

pub fn log_density<'call, M>(model: &'call M, observations: &'call Observations, sigma: StrictlyPositiveFinite) -> Result<impl Fn(&[f64], &mut [f64]) -> f64 + Sync + 'call, RegressionError>
where M: Model {
    single_response(observations)?;
    let (scales, precision) = (scales(observations), sigma.get().powi(-2));
    Ok(move |point: &[f64], slot: &mut [f64]| {
        let (value, slope) = gradient(
            |parameters: DVector<DualDVec64>| residuals(model, observations, &scales, parameters.as_view()).map(|residual| residual.powi(2)).sum::<DualDVec64>(),
            &DVector::from_column_slice(point),
        );
        slot.copy_from_slice((slope * (-0.5 * precision)).as_slice());
        value * precision * -0.5
    })
}

// --- [READINGS]

pub fn uncertainty(estimate: &Estimate, estimator: Estimator) -> Result<Vec<Uncertainty>, NEVec<RegressionError>> {
    let (pseudoinverse, points, freedom) = (&estimate.pseudoinverse, estimate.leverage.len(), estimate.freedom());
    let gram = LazyCell::new(|| pseudoinverse * pseudoinverse.transpose());
    let scored = |factors: &DVector<f64>| pseudoinverse.map_with_location(|_, column, value| value * factors[column]);
    let readings = estimate.residuals.row_iter().zip(estimate.parameters.column_iter()).enumerate().map(|(response, (lack, parameters))| {
        let reduced = lack.norm_squared() / freedom;
        match estimator {
            Estimator::ReducedChiSquare => Validated::Good((&*gram * reduced, reduced, freedom)),
            Estimator::Known(sigma) => Validated::Good((&*gram * sigma.get().powi(2), sigma.get().powi(2), f64::INFINITY)),
            Estimator::Hc3 => {
                let factors = lack.transpose().zip_map(&estimate.leverage, |entry, leverage| entry / (1.0 - leverage));
                let influence = scored(&factors);
                factors
                    .iter()
                    .positions(|value| !value.is_finite())
                    .map(|point| Err(RegressionError::Influence { response, point }))
                    .collect::<Validated<(), _>>()
                    .map(|()| (&influence * influence.transpose(), reduced, freedom))
            }
            Estimator::NeweyWest { lags } => {
                let influence = scored(&lack.transpose());
                let reach = lags.get().min(points.saturating_sub(1));
                let serial = (1..=reach).fold(&influence * influence.transpose(), |total, lag| {
                    let cross = influence.columns(lag, points - lag) * influence.columns(0, points - lag).transpose();
                    total + (&cross + cross.transpose()) * (1.0 - lag as f64 / (reach + 1) as f64)
                });
                Validated::Good((serial * (points as f64 / freedom), reduced, freedom))
            }
        }
        .map(|(covariance, noise, freedom)| Uncertainty { parameters: parameters.into_owned(), covariance, noise, freedom })
    });
    readings.collect::<Validated<Vec<_>, _>>().ok()
}

pub fn observed_information<M>(model: &M, observations: &Observations, loss: Loss, estimate: &Estimate) -> Result<Uncertainty, NEVec<RegressionError>>
where M: Model {
    single_response(observations)?;
    let parameters = estimate.parameters.column(0).into_owned();
    let weights = scales(observations);
    let freedom = estimate.freedom();
    let (function, scale) = rho(loss);
    let count = parameters.len();
    let (value, curvature) =
        izip!(observations.sites.column_iter(), observations.values.column_iter(), weights.iter()).fold((0.0, DMatrix::<f64>::zeros(count, count)), |(value, curvature), (site, observed, &weight)| {
            let (residual, slope, bend) = hessian(
                |point: DVector<Dual2DVec64>| {
                    model.evaluate(site.map(Dual2DVec64::from_re).as_view(), point.as_view()).mul_add(Dual2DVec64::from_re(weight), Dual2DVec64::from_re(-observed[0] * weight))
                },
                &parameters,
            );
            let term = function.evaluate_scaled(residual, scale);
            (2.0_f64.mul_add(term.value, value), curvature + (&slope * slope.transpose() * term.second_derivative + bend * term.first_derivative) * 2.0)
        });
    (value.is_finite() && curvature.iter().all(|entry| entry.is_finite())).ok_or_else(|| RegressionError::Overflow { parameters: estimate.parameters.clone(), residual: value })?;
    let noise = value / freedom;
    let spectrum = MatRef::from_column_major_slice(curvature.as_slice(), count, count)
        .self_adjoint_eigen(Side::Lower)
        .map_err(|EvdError::NoConvergence| RegressionError::Analysis(AnalysisError::NoConvergence))?;
    let eigenvalues = DVector::from_iterator(count, spectrum.S().column_vector().iter().copied());
    let threshold = f64::EPSILON * count as f64 * eigenvalues.amax();
    let minimum = eigenvalues.min();
    (minimum >= -threshold).ok_or(RegressionError::Information { curvature: minimum })?;
    let vectors = spectrum.U();
    let eigenvectors = DMatrix::from_fn(count, count, |row, column| vectors[(row, column)]);
    let gains = eigenvalues.map(|eigenvalue| if eigenvalue > threshold { 2.0 * noise / eigenvalue } else { 0.0 });
    Ok(Uncertainty { parameters, covariance: eigenvectors.map_with_location(|_, column, entry| entry * gains[column]) * eigenvectors.transpose(), noise, freedom })
}

pub fn influence(estimate: &Estimate) -> Result<Vec<Influence>, NEVec<RegressionError>> {
    let (leverage, freedom) = (&estimate.leverage, estimate.freedom());
    let count = leverage.len() as f64;
    let effective = count - freedom;
    let readings = estimate.residuals.row_iter().enumerate().map(|(response, lack)| {
        let magnitude = lack.amax();
        let normalized = if magnitude == 0.0 { lack.transpose() } else { lack.transpose() / magnitude };
        let sum = normalized.norm_squared();
        let reduced = sum / freedom;
        let studentized = if magnitude == 0.0 { DVector::zeros(leverage.len()) } else { normalized.zip_map(leverage, |entry, hat| entry / (reduced * (1.0 - hat)).sqrt()) };
        let cook = studentized.zip_map(leverage, |value, hat| value.powi(2) * hat / (effective * (1.0 - hat)));
        let deleted = lack.transpose().zip_map(leverage, |entry, hat| (entry / (1.0 - hat)).powi(2));
        let press = deleted.sum();
        let aicc = (magnitude > 0.0 && freedom > 1.0)
            .then(|| count.mul_add(2.0_f64.mul_add(magnitude.ln(), (sum / count).ln()), 2.0_f64.mul_add(effective, 2.0 * effective * (effective + 1.0) / (freedom - 1.0))))
            .filter(|value| value.is_finite());
        izip!(studentized.iter(), cook.iter(), deleted.iter())
            .positions(|(student, cook, deleted)| !student.is_finite() || !cook.is_finite() || !deleted.is_finite())
            .map(|point| Err(RegressionError::Influence { response, point }))
            .collect::<Validated<(), _>>()
            .map(|()| Influence { studentized, cook, press, aicc })
    });
    readings.collect::<Validated<Vec<_>, _>>().ok()
}

pub fn band(prediction: &Prediction<f64>, level: OpenUnitInterval, band: Band) -> Result<Vec<RangeInclusive<f64>>, StudentsTError> {
    let probability = f64::midpoint(1.0, level.into_inner());
    let critical = if prediction.freedom.is_infinite() { Normal::standard().inverse_cdf(probability) } else { StudentsT::new(0.0, 1.0, prediction.freedom)?.inverse_cdf(probability) };
    Ok(izip!(prediction.mean.iter(), prediction.variance.iter(), prediction.noise.iter())
        .map(|(&mean, &variance, &noise)| {
            let half = critical
                * match band {
                    Band::Confidence => variance,
                    Band::Prediction => variance + noise,
                }
                .sqrt();
            RangeInclusive { start: mean - half, last: mean + half }
        })
        .collect())
}
