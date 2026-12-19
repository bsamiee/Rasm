#![feature(const_convert, const_trait_impl, control_flow_into_value, default_field_values, deref_patterns, float_minimum_maximum, integer_casts, mut_restriction)]

use core::borrow::Borrow;
use core::range::RangeInclusive;
use core::{fmt, iter};

use bilby::QuadratureError;
use csaps::CsapsError;
use faer::MatMut;
use itertools::{Itertools as _, iproduct, izip};
use nalgebra::{DMatrix, DMatrixView, DVector, Dim, Matrix, RawStorage, Scalar};
use ndarray::ShapeError;
use nonempty_collections::NEVec;
use num_dual::DualNum;
use rasm_stats::{BoundsError, OpenUnitInterval};
use serde::{Deserialize, Serialize};
use spade::InsertionError;
use statrs::distribution::{ContinuousCDF as _, Normal, StudentsT, StudentsTError};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Input {
    Sites,
    Values,
    Weights,
    Responses,
    Exponents,
    Coefficients,
    Covariance,
    Starts,
    Axes,
    Readings,
    #[display("length scales")]
    Lengths,
    #[display("integrand output")]
    Integrand,
    Equations,
    #[display("sites along dimension {dimension}")]
    AxisSites {
        dimension: usize,
    },
    #[display("weights along dimension {dimension}")]
    AxisWeights {
        dimension: usize,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Breakdown {
    #[display("interpolant is not finite")]
    Interpolant,
    #[display("kernel covariance is not positive definite")]
    Kernel,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Placement {
    #[display("falls outside the representable range")]
    Unrepresentable,
    #[display("does not exceed its predecessor")]
    Unordered,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Band {
    Confidence,
    Prediction,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, almost::F64_TOLERANCE);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Observations {
    pub mut(self) sites: DMatrix<f64>,
    pub mut(self) values: DMatrix<f64>,
    pub mut(self) weights: DVector<f64>,
}

impl Observations {
    pub fn new(sites: DMatrix<f64>, values: DMatrix<f64>, weights: Option<DVector<f64>>) -> Result<Self, NEVec<AnalysisError>> {
        let points = sites.ncols();
        let weights = weights.unwrap_or_else(|| DVector::repeat(points, 1.0));
        iter::chain(
            [(Input::Values, values.ncols()), (Input::Weights, weights.len())].map(|(input, found)| (found == points).ok_or(AnalysisError::Shape { input, expected: points, found })),
            refused_sites(&sites, |coordinate: &f64| coordinate.is_finite()),
        )
        .chain(finite(values.iter(), |entry| {
            let (response, point) = values.vector_to_matrix_index(entry);
            AnalysisError::Value { index: vec![response, point] }
        }))
        .chain(refused_weights(None, weights.iter()))
        .collect::<Validated<(), _>>()
        .ok()
        .map(|()| Self { sites, values, weights })
    }

    pub fn determines(&self, parameters: usize) -> Result<(), AnalysisError> {
        (self.sites.ncols() > parameters).ok_or(AnalysisError::Underdetermined { found: self.sites.ncols(), needed: parameters.saturating_add(1) })
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Polynomial {
    pub exponents: DMatrix<u8>,
    pub coefficients: DMatrix<f64>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Prediction<T> {
    pub mean: DVector<T>,
    pub variance: DVector<T>,
    pub noise: DVector<T>,
    pub freedom: f64,
}

impl Prediction<f64> {
    pub fn bands(&self, level: OpenUnitInterval, band: Band) -> Result<Vec<RangeInclusive<f64>>, StudentsTError> {
        let probability = (1.0 - level.into_inner()) / 2.0;
        let critical = (self.freedom != f64::INFINITY)
            .then(|| StudentsT::new(0.0, 1.0, self.freedom))
            .transpose()?
            .map_or_else(|| Normal::standard().inverse_cdf(probability), |distribution| distribution.inverse_cdf(probability));
        Ok(izip!(self.mean.iter(), self.variance.iter(), self.noise.iter())
            .map(|(&mean, &variance, &noise)| {
                let half = -critical
                    * match band {
                        Band::Confidence => variance,
                        Band::Prediction => variance + noise,
                    }
                    .sqrt();
                RangeInclusive { start: mean - half, last: mean + half }
            })
            .collect())
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error)]
pub enum RootSource {
    Bounds(BoundsError),
    Bracket(Box<basin::RootError<AnalysisError>>),
    Basin(Box<basin::ConstraintSolveError<AnalysisError>>),
}

#[derive(Debug, thiserror::Error)]
pub enum AnalysisError {
    #[error("{input} holds {found} entries where {expected} are needed")]
    Shape { input: Input, expected: usize, found: usize },
    #[error("site {point} along dimension {dimension} {placement}")]
    Site { dimension: usize, point: usize, placement: Placement },
    #[error("value [{}] is not finite", .index.iter().format(", "))]
    Value { index: Vec<usize> },
    #[error("weight {point}{} is {weight}, not a positive finite number", fmt::from_fn(|formatter| .dimension.map_or(Ok(()), |dimension| write!(formatter, " along dimension {dimension}"))))]
    Weight { dimension: Option<usize>, point: usize, weight: f64 },
    #[error("{found} points where {needed} are needed")]
    Underdetermined { found: usize, needed: usize },
    #[error("{at} falls outside the span of dimension {dimension}")]
    Outside { dimension: usize, at: f64 },
    #[error("sites along dimension {dimension} span {span}, reaching their period {period}")]
    Period { dimension: usize, span: f64, period: f64 },
    #[error("{breakdown} at point {point}")]
    Point { breakdown: Breakdown, point: usize },
    #[error("numerical solver did not converge")]
    NoConvergence,
    #[error("polynomial is identically zero")]
    Zero,
    #[error("coefficient {index} of {coefficient} over leading coefficient {leading} is not finite")]
    Coefficient { index: usize, coefficient: f64, leading: f64 },
    #[error("function is not finite over {}", .interval.iter().format_with(", ", |range, write| write(&format_args!("[{}, {}]", range.start, range.last))))]
    Function { interval: Vec<RangeInclusive<f64>> },
    #[error("cannot find a root over [{}, {}]", .bracket.start, .bracket.last)]
    Root { bracket: RangeInclusive<f64>, source: RootSource },
    #[error("search stopped on [{}, {}]: {report:?}", .bracket.start, .bracket.last)]
    SearchStopped { bracket: RangeInclusive<f64>, report: basin::TerminationReport<f64> },
    #[error("root {root} has no finite parameter derivative")]
    Tangent { root: f64 },
    #[error("newton iteration stopped at residual {residual} at {point}")]
    System { point: DVector<f64>, residual: f64 },
    #[error("integral {estimate} holds error estimate {error} past tolerance")]
    Integral { estimate: f64, error: f64 },
    #[error("breakline from site {from} to site {to} joins no two distinct sites or crosses another")]
    Breakline { from: usize, to: usize },
    #[error("drift term {term} is collinear with earlier terms at the sites")]
    Drift { term: usize },
    #[error(transparent)]
    Quadrature(#[from] QuadratureError),
    #[error(transparent)]
    Spline(#[from] CsapsError),
    #[error(transparent)]
    Triangulation(#[from] InsertionError),
    #[error(transparent)]
    Reshape(#[from] ShapeError),
}

impl From<AnalysisError> for NEVec<AnalysisError> {
    fn from(value: AnalysisError) -> Self { Self::new(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn design<T>(exponents: &DMatrix<u8>, sites: &DMatrixView<'_, T>) -> DMatrix<T>
where T: DualNum<Primitive = f64> {
    DMatrix::from_iterator(
        sites.ncols(),
        exponents.ncols(),
        iproduct!(exponents.column_iter(), sites.column_iter()).map(|(term, site)| iter::zip(site.iter(), term.iter()).map(|(value, &exponent)| value.powi(i32::from(exponent))).product::<T>()),
    )
}

fn finite<I>(entries: I, refusal: impl Fn(usize) -> AnalysisError) -> impl Iterator<Item = Result<(), AnalysisError>>
where I: IntoIterator<Item: Borrow<f64>> {
    entries.into_iter().positions(|entry| !entry.borrow().is_finite()).map(move |index| Err(refusal(index)))
}

fn refused_sites<T, R, C, S>(sites: &Matrix<T, R, C, S>, representable: impl Fn(&T) -> bool) -> impl Iterator<Item = Result<(), AnalysisError>>
where
    T: Scalar,
    R: Dim,
    C: Dim,
    S: RawStorage<T, R, C>,
{
    sites.iter().positions(move |coordinate| !representable(coordinate)).map(move |entry| {
        let (dimension, point) = sites.vector_to_matrix_index(entry);
        Err(AnalysisError::Site { dimension, point, placement: Placement::Unrepresentable })
    })
}

fn refused_weights<'weights>(dimension: Option<usize>, weights: impl IntoIterator<Item = &'weights f64>) -> impl Iterator<Item = Result<(), AnalysisError>> {
    weights.into_iter().enumerate().filter(|&(_, &weight)| !weight.is_finite() || weight <= 0.0).map(move |(point, &weight)| Err(AnalysisError::Weight { dimension, point, weight }))
}

fn joined<T>(outcomes: impl IntoIterator<Item = Result<T, NEVec<AnalysisError>>>) -> Result<Vec<T>, NEVec<AnalysisError>> {
    outcomes.into_iter().map(|outcome| outcome.map_or_else(Validated::Fail, Validated::Good)).collect::<Validated<_, _>>().ok()
}

fn matrix_mut(matrix: &mut DMatrix<f64>) -> MatMut<'_, f64> {
    let (rows, columns) = matrix.shape();
    MatMut::from_column_major_slice_mut(matrix.as_mut_slice(), rows, columns)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod quadrature;
pub mod regression;
pub mod roots;
pub mod scattered;
pub mod splines;
