use core::f64::consts::{LOG2_E, TAU};
use core::iter;
use std::sync::LazyLock;

use faer::linalg::cholesky::llt::factor::LltError;
use faer::linalg::solvers::{Llt, Solve as _};
use faer::{MatRef, Side};
use itertools::izip;
use nalgebra::{DMatrix, DMatrixView, DVector, DVectorView, Dyn, MatrixView2xX, Point2, U1};
use nonempty_collections::NEVec;
use rayon::iter::{IndexedParallelIterator as _, ParallelIterator as _};
use spade::handles::{FixedVertexHandle, VertexHandle};
use spade::{ConstrainedDelaunayTriangulation, DelaunayTriangulation, FloatTriangulation as _, HasPosition, HierarchyHintGenerator, InsertionError, Triangulation as _};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use crate::{AnalysisError, Breakdown, Input, Observations, Polynomial, Prediction, design, finite, matrix_mut, refused_sites};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Interpolant {
    NearestNeighbor,
    NaturalNeighbor,
    Gradient(PositiveFinite),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kernel {
    Exponential,
    Matern32,
    Matern52,
    Gaussian,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TASK_EVALUATIONS: usize = 8192;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Observation {
    pub position: Point2<f64>,
    pub index: usize,
    pub value: f64,
}

impl HasPosition for Observation {
    type Scalar = f64;

    fn position(&self) -> spade::Point2<f64> { spade::mitigate_underflow(<[f64; 2]>::from(self.position).into()) }
}

#[derive(Debug, Clone)]
pub struct Kriging {
    sites: DMatrix<f64>,
    lengths: DVector<f64>,
    variance: f64,
    kernel: Kernel,
    nugget: f64,
    whitened: DMatrix<f64>,
    pub mut(self) drift: Polynomial,
    weights: DMatrix<f64>,
    factor: Llt<f64>,
    trend: Llt<f64>,
    pub mut(self) likelihood: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRIANGULATIONS]

fn observations(sites: MatrixView2xX<'_, f64, U1, Dyn>, values: DVectorView<'_, f64>) -> Result<Vec<Observation>, NEVec<AnalysisError>> {
    iter::once((values.len() == sites.ncols()).ok_or(AnalysisError::Shape { input: Input::Values, expected: sites.ncols(), found: values.len() }))
        .chain(refused_sites(&sites, |&coordinate: &f64| matches!(spade::validate_coordinate(coordinate), Ok(()) | Err(InsertionError::TooSmall))))
        .chain(finite(values.iter(), |point| AnalysisError::Value { index: vec![point] }))
        .collect::<Validated<(), _>>()
        .ok()?;
    Ok(iter::zip(sites.column_iter(), values.iter()).enumerate().map(|(index, (site, &value))| Observation { position: Point2::new(site.x, site.y), index, value }).collect())
}

pub fn triangulate(sites: MatrixView2xX<'_, f64, U1, Dyn>, values: DVectorView<'_, f64>) -> Result<DelaunayTriangulation<Observation, (), (), (), HierarchyHintGenerator<f64>>, NEVec<AnalysisError>> {
    DelaunayTriangulation::bulk_load_stable(observations(sites, values)?).map_err(|source| AnalysisError::from(source).into())
}

pub fn constrain(
    sites: MatrixView2xX<'_, f64, U1, Dyn>,
    values: DVectorView<'_, f64>,
    breaklines: &[[usize; 2]],
) -> Result<ConstrainedDelaunayTriangulation<Observation, (), (), (), HierarchyHintGenerator<f64>>, NEVec<AnalysisError>> {
    let points = sites.ncols();
    breaklines.iter().filter(|&&[from, to]| from == to || from >= points || to >= points).map(|&[from, to]| Err(AnalysisError::Breakline { from, to })).collect::<Validated<(), _>>().ok()?;
    let mut conflicts = Vec::new();
    let constrained = ConstrainedDelaunayTriangulation::try_bulk_load_cdt(observations(sites, values)?, breaklines.to_vec(), |edge| conflicts.push(edge)).map_err(AnalysisError::from)?;
    let named = |vertex: usize| constrained.vertex(FixedVertexHandle::from_index(vertex)).data().index;
    conflicts.into_iter().map(|[from, to]| Err(AnalysisError::Breakline { from: named(from), to: named(to) })).collect::<Validated<(), _>>().ok()?;
    Ok(constrained)
}

fn query<S, M>(
    sites: MatrixView2xX<'_, f64, U1, Dyn>,
    init: impl Fn() -> S + Send + Sync,
    answer: impl Fn(&mut S, spade::Point2<f64>) -> Option<M> + Send + Sync,
    finite: impl Fn(&M) -> bool + Sync,
) -> Result<Vec<Option<M>>, NEVec<AnalysisError>>
where
    M: Send,
{
    refused_sites(&sites, |coordinate: &f64| coordinate.is_finite()).collect::<Validated<(), _>>().ok()?;
    sites
        .par_column_iter()
        .enumerate()
        .map_init(init, |state, (point, site)| {
            let position = spade::mitigate_underflow(spade::Point2::new(site.x, site.y));
            let value = match spade::validate_vertex(&position) {
                Ok(()) => answer(state, position),
                Err(InsertionError::TooSmall | InsertionError::TooLarge | InsertionError::NAN) => None,
            };
            match value {
                Some(value) if !finite(&value) => Err(AnalysisError::Point { breakdown: Breakdown::Interpolant, point }),
                value => Ok(value),
            }
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
}

pub fn interpolate(
    triangulation: &DelaunayTriangulation<Observation, (), (), (), HierarchyHintGenerator<f64>>,
    sites: MatrixView2xX<'_, f64, U1, Dyn>,
    interpolant: Interpolant,
) -> Result<Vec<Option<f64>>, NEVec<AnalysisError>> {
    let value = |vertex: VertexHandle<'_, Observation>| vertex.data().value;
    let slopes = LazyLock::new(|| triangulation.natural_neighbor().estimate_gradients(value));
    query(
        sites,
        || triangulation.natural_neighbor(),
        |neighbor, position| match interpolant {
            Interpolant::NearestNeighbor => triangulation.nearest_neighbor(position).map(value),
            Interpolant::NaturalNeighbor => neighbor.interpolate(value, position),
            Interpolant::Gradient(flatness) => neighbor.interpolate_gradient(value, &*slopes, flatness.get(), position),
        },
        |value: &f64| value.is_finite(),
    )
}

pub fn barycentric(
    triangulation: &ConstrainedDelaunayTriangulation<Observation, (), (), (), HierarchyHintGenerator<f64>>,
    sites: MatrixView2xX<'_, f64, U1, Dyn>,
) -> Result<Vec<Option<f64>>, NEVec<AnalysisError>> {
    query(sites, || triangulation.barycentric(), |barycentric, position| barycentric.interpolate(|vertex| vertex.data().value, position), |value: &f64| value.is_finite())
}

pub fn gradients(
    triangulation: &DelaunayTriangulation<Observation, (), (), (), HierarchyHintGenerator<f64>>,
    sites: MatrixView2xX<'_, f64, U1, Dyn>,
) -> Result<Vec<Option<[f64; 2]>>, NEVec<AnalysisError>> {
    let slope = triangulation.natural_neighbor().estimate_gradients(|vertex: VertexHandle<'_, Observation>| vertex.data().value);
    query(
        sites,
        || (triangulation.natural_neighbor(), Vec::new()),
        |(neighbor, weights), position| {
            neighbor.get_weights(position, weights);
            (!weights.is_empty()).then(|| {
                weights.iter().fold([0.0_f64; 2], |[east, north], &(vertex, weight)| {
                    let [along_east, along_north] = slope(triangulation.vertex(vertex));
                    [along_east.mul_add(weight, east), along_north.mul_add(weight, north)]
                })
            })
        },
        |slope: &[f64; 2]| slope.iter().all(|along| along.is_finite()),
    )
}

// --- [KRIGING]

fn correlation(kernel: Kernel, lengths: &DVector<f64>, first: DVectorView<'_, f64>, second: DVectorView<'_, f64>) -> f64 {
    let distance = izip!(first.iter(), second.iter(), lengths.iter())
        .map(|(near, far, length)| {
            let difference = near - far;
            if difference.is_finite() { difference / length } else { near / length - far / length }.powi(2)
        })
        .sum::<f64>()
        .sqrt();
    let subnormal = |scaled: f64| scaled * LOG2_E > 1.0 - f64::from(f64::MIN_EXP);
    match kernel {
        _ if distance.is_infinite() => 0.0,
        Kernel::Exponential => (-distance).exp(),
        Kernel::Matern32 => {
            let scaled = 3.0_f64.sqrt() * distance;
            if subnormal(scaled) { (scaled.ln_1p() - scaled).exp() } else { (1.0 + scaled) * (-scaled).exp() }
        }
        Kernel::Matern52 => {
            let scaled = 5.0_f64.sqrt() * distance;
            if subnormal(scaled) {
                let share = scaled / (1.0 + scaled);
                (2.0_f64.mul_add(scaled.ln_1p(), (share * (share / 3.0 - 1.0)).ln_1p()) - scaled).exp()
            } else {
                (1.0 + scaled + scaled * scaled / 3.0) * (-scaled).exp()
            }
        }
        Kernel::Gaussian => (-0.5 * distance * distance).exp(),
    }
}

impl Kriging {
    pub fn fit(
        observations: &Observations,
        kernel: Kernel,
        lengths: &[StrictlyPositiveFinite],
        variance: StrictlyPositiveFinite,
        noise: Option<StrictlyPositiveFinite>,
        drift: DMatrix<u8>,
    ) -> Result<Self, NEVec<AnalysisError>> {
        let Observations { sites, values, weights: observation_weights } = observations;
        let (dimensions, points) = sites.shape();
        let terms = drift.ncols();
        let log_determinant = |factor: &Llt<f64>| factor.L().diagonal().column_vector().iter().map(|entry| 2.0 * entry.ln()).sum::<f64>();
        [
            (lengths.len() == dimensions).ok_or(AnalysisError::Shape { input: Input::Lengths, expected: dimensions, found: lengths.len() }),
            (drift.nrows() == dimensions).ok_or(AnalysisError::Shape { input: Input::Exponents, expected: dimensions, found: drift.nrows() }),
            observations.determines(terms),
        ]
        .into_iter()
        .collect::<Validated<(), _>>()
        .ok()?;
        let lengths = DVector::from_iterator(dimensions, lengths.iter().map(StrictlyPositiveFinite::get));
        let variance = variance.get();
        let nugget = noise.map_or_default(f64::from);
        let mut covariance = DMatrix::<f64>::zeros(points, points);
        covariance.par_column_iter_mut().with_min_len(TASK_EVALUATIONS.div_ceil(points)).enumerate().for_each(|(column, mut entries)| {
            entries[column] = variance + nugget / observation_weights[column];
            let anchor = sites.column(column);
            entries.iter_mut().enumerate().skip(column + 1).for_each(|(row, entry)| {
                *entry = variance * correlation(kernel, &lengths, sites.column(row), anchor);
            });
        });
        let factor = MatRef::from_column_major_slice(covariance.as_slice(), points, points)
            .llt(Side::Lower)
            .map_err(|LltError::NonPositivePivot { index }| AnalysisError::Point { breakdown: Breakdown::Kernel, point: index })?;
        let mut whitened = design(&drift, &sites.as_view());
        factor.L().solve_lower_triangular_in_place(matrix_mut(&mut whitened));
        let gram = whitened.tr_mul(&whitened);
        let trend = MatRef::from_column_major_slice(gram.as_slice(), terms, terms).llt(Side::Lower).map_err(|LltError::NonPositivePivot { index }| AnalysisError::Drift { term: index })?;
        let mut weights = values.transpose();
        factor.L().solve_lower_triangular_in_place(matrix_mut(&mut weights));
        let mut coefficients = whitened.tr_mul(&weights);
        trend.solve_in_place(matrix_mut(&mut coefficients));
        weights.gemm(-1.0, &whitened, &coefficients, 1.0);
        let determinants = log_determinant(&factor) + log_determinant(&trend);
        let likelihood = -0.5 * (values.nrows() as f64).mul_add(((points - terms) as f64).mul_add(TAU.ln(), determinants), weights.norm_squared());
        factor.L().transpose().solve_upper_triangular_in_place(matrix_mut(&mut weights));
        Ok(Self { sites: sites.clone(), lengths, variance, kernel, nugget, whitened, drift: Polynomial { exponents: drift, coefficients }, weights, factor, trend, likelihood })
    }

    pub fn predict(&self, sites: DMatrixView<'_, f64>) -> Result<Vec<Prediction<f64>>, NEVec<AnalysisError>> {
        let dimensions = self.sites.nrows();
        iter::once((sites.nrows() == dimensions).ok_or(AnalysisError::Shape { input: Input::Sites, expected: dimensions, found: sites.nrows() }))
            .chain(refused_sites(&sites, |coordinate: &f64| coordinate.is_finite()))
            .collect::<Validated<(), _>>()
            .ok()?;
        let mut cross = DMatrix::<f64>::zeros(self.sites.ncols(), sites.ncols());
        cross.par_column_iter_mut().with_min_len(TASK_EVALUATIONS.div_ceil(self.sites.ncols())).zip(sites.par_column_iter()).for_each(|(mut entries, query)| {
            iter::zip(entries.iter_mut(), self.sites.column_iter()).for_each(|(entry, known)| *entry = self.variance * correlation(self.kernel, &self.lengths, known, query));
        });
        let mut gap = design(&self.drift.exponents, &sites).transpose();
        let mut means = self.drift.coefficients.tr_mul(&gap);
        means.gemm_tr(1.0, &self.weights, &cross, 1.0);
        self.factor.L().solve_lower_triangular_in_place(matrix_mut(&mut cross));
        gap.gemm_tr(-1.0, &self.whitened, &cross, 1.0);
        self.trend.L().solve_lower_triangular_in_place(matrix_mut(&mut gap));
        let variance =
            DVector::from_iterator(sites.ncols(), iter::zip(cross.column_iter(), gap.column_iter()).map(|(cross, gap)| (self.variance - cross.norm_squared() + gap.norm_squared()).max(0.0)));
        let noise = DVector::repeat(sites.ncols(), self.nugget);
        Ok(means.row_iter().map(|mean| Prediction { mean: mean.transpose(), variance: variance.clone(), noise: noise.clone(), freedom: f64::INFINITY }).collect())
    }
}
