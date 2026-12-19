use core::f64::consts::{LOG2_E, TAU};
use core::iter;
use std::sync::LazyLock;

use faer::dyn_stack::{MemBuffer, MemStack};
use faer::linalg::cholesky::llt::factor::{LltError, LltRegularization, cholesky_in_place, cholesky_in_place_scratch};
use faer::linalg::matmul::matmul;
use faer::{Accum, Mat, MatMut, MatRef, Spec, get_global_parallelism};
use itertools::izip;
use nalgebra::{DMatrix, DMatrixView, DVector, DVectorView, Dyn, MatrixView2xX, Point2, U1};
use nonempty_collections::NEVec;
use rayon::iter::{IndexedParallelIterator as _, ParallelIterator as _};
use spade::handles::{FixedVertexHandle, VertexHandle};
use spade::{ConstrainedDelaunayTriangulation, DelaunayTriangulation, FloatTriangulation as _, HasPosition, HierarchyHintGenerator, InsertionError, Triangulation as _};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use crate::errors::{AnalysisError, Breakdown, Input, finite, refused_sites};
use crate::regression::polynomial::{Polynomial, design};
use crate::{Observations, Prediction};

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
    orthogonal: Mat<f64>,
    pub mut(self) drift: Polynomial,
    weights: Mat<f64>,
    lower: Mat<f64>,
    upper: Mat<f64>,
    pub mut(self) likelihood: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRIANGULATIONS]

fn observations(sites: MatrixView2xX<'_, f64, U1, Dyn>, values: DVectorView<'_, f64>) -> Result<Vec<Observation>, NEVec<AnalysisError>> {
    iter::once(Input::Values.expects(sites.ncols(), values.len()))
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
    let position = |index| {
        let site = sites.column(index);
        spade::mitigate_underflow(spade::Point2::new(site.x, site.y))
    };
    breaklines
        .iter()
        .filter(|&&[from, to]| from == to || from >= points || to >= points || position(from) == position(to))
        .map(|&[from, to]| Err(AnalysisError::Breakline { from, to }))
        .collect::<Validated<(), _>>()
        .ok()?;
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
            match difference {
                finite if finite.is_finite() => finite / length,
                _ => near / length - far / length,
            }
            .powi(2)
        })
        .sum::<f64>()
        .sqrt();
    let subnormal = |scaled: f64| scaled * LOG2_E > 1.0 - f64::from(f64::MIN_EXP);
    match kernel {
        _ if distance.is_infinite() => 0.0,
        Kernel::Exponential => (-distance).exp(),
        Kernel::Matern32 => {
            let scaled = 3.0_f64.sqrt() * distance;
            match scaled {
                tail if subnormal(tail) => (tail.ln_1p() - tail).exp(),
                _ => (1.0 + scaled) * (-scaled).exp(),
            }
        }
        Kernel::Matern52 => {
            let scaled = 5.0_f64.sqrt() * distance;
            match scaled {
                tail if subnormal(tail) => (tail.ln_1p() + (tail * (tail / (1.0 + tail)) / 3.0).ln_1p() - tail).exp(),
                _ => (1.0 + scaled + scaled * scaled / 3.0) * (-scaled).exp(),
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
        let Observations { sites, values, weights: observation_weights, .. } = observations;
        let (dimensions, points) = sites.shape();
        let terms = drift.ncols();
        [Input::Lengths.expects(dimensions, lengths.len()), Input::Exponents.expects(dimensions, drift.nrows()), observations.determines(terms)].into_iter().collect::<Validated<(), _>>().ok()?;
        let lengths = DVector::from_iterator(dimensions, lengths.iter().map(StrictlyPositiveFinite::get));
        let variance = variance.get();
        let nugget = noise.map_or_default(f64::from);
        let mut lower = Mat::zeros(points, points);
        lower.par_col_iter_mut().with_min_len(TASK_EVALUATIONS.div_ceil(points)).enumerate().for_each(|(column, mut entries)| {
            entries[column] = variance + nugget / observation_weights[column];
            let anchor = sites.column(column);
            entries.iter_mut().enumerate().skip(column + 1).for_each(|(row, entry)| {
                *entry = variance * correlation(kernel, &lengths, sites.column(row), anchor);
            });
        });
        let parallelism = get_global_parallelism();
        let mut scratch = MemBuffer::new(cholesky_in_place_scratch::<f64>(points, parallelism, Spec::default()));
        cholesky_in_place(lower.as_mut(), LltRegularization::default(), parallelism, MemStack::new(&mut scratch), Spec::default())
            .map_err(|LltError::NonPositivePivot { index }| AnalysisError::Point { breakdown: Breakdown::Kernel, point: index })?;
        let mut whitened = design(&drift, &sites.as_view())?;
        lower.solve_lower_triangular_in_place(MatMut::from_column_major_slice_mut(whitened.as_mut_slice(), points, terms));
        let basis = MatRef::from_column_major_slice(whitened.as_slice(), points, terms);
        let mut weights = Mat::from_fn(points, values.nrows(), |point, response| values[(response, point)]);
        lower.solve_lower_triangular_in_place(weights.as_mut());
        let (orthogonal, upper, mut coefficients) = match terms {
            1 => {
                let length = basis.norm_l2();
                (length.is_finite() && length > 0.0).ok_or(AnalysisError::Drift { term: 0 })?;
                let axis = Mat::from_fn(points, 1, |point, _| basis[(point, 0)] / length);
                let projection = Mat::from_fn(1, weights.ncols(), |_, response| iter::zip(axis.col(0).iter(), weights.col(response).iter()).map(|(direction, value)| direction * value).sum::<f64>());
                (axis, Mat::full(1, 1, length), projection)
            }
            _ => {
                let trend = basis.qr();
                let orthogonal = trend.compute_thin_Q();
                let projection = orthogonal.transpose() * &weights;
                (orthogonal, trend.thin_R().to_owned(), projection)
            }
        };
        upper
            .diagonal()
            .column_vector()
            .iter()
            .zip(whitened.column_iter())
            .enumerate()
            .find(|&(_, (&pivot, column))| !pivot.is_finite() || pivot.abs() <= (f64::EPSILON * points as f64) * column.amax())
            .map_or(Ok(()), |(term, _)| Err(AnalysisError::Drift { term }))?;
        matmul(weights.as_mut(), Accum::Add, orthogonal.as_ref(), coefficients.as_ref(), -1.0, parallelism);
        let log_determinant = |triangular: MatRef<'_, f64>| triangular.diagonal().column_vector().iter().map(|value| 2.0 * value.abs().ln()).sum::<f64>();
        let determinants = log_determinant(lower.as_ref()) + log_determinant(upper.as_ref());
        let likelihood = -0.5 * (values.nrows() as f64).mul_add(((points - terms) as f64).mul_add(TAU.ln(), determinants), weights.norm_l2().powi(2));
        upper.solve_upper_triangular_in_place(coefficients.as_mut());
        let coefficients = DMatrix::from_iterator(terms, values.nrows(), coefficients.col_iter().flat_map(|column| column.iter().copied()));
        lower.transpose().solve_upper_triangular_in_place(weights.as_mut());
        Ok(Self { sites: sites.clone(), lengths, variance, kernel, nugget, orthogonal, drift: Polynomial { exponents: drift, coefficients }, weights, lower, upper, likelihood })
    }

    pub fn predict(&self, sites: DMatrixView<'_, f64>) -> Result<Vec<Prediction<f64>>, NEVec<AnalysisError>> {
        let (dimensions, samples) = self.sites.shape();
        iter::once(Input::Sites.expects(dimensions, sites.nrows())).chain(refused_sites(&sites, |coordinate: &f64| coordinate.is_finite())).collect::<Validated<(), _>>().ok()?;
        let coefficients = &self.drift.coefficients;
        let (queries, terms, responses) = (sites.ncols(), coefficients.nrows(), coefficients.ncols());
        let trend = MatRef::from_column_major_slice(coefficients.as_slice(), terms, responses).transpose();
        let stride = TASK_EVALUATIONS.div_ceil(samples);
        let capacity = samples.max(stride);
        let mut cross = Mat::zeros(samples, queries.min(capacity));
        let mut means = Mat::zeros(responses, queries);
        let mut variance = DVector::zeros(queries);
        let parallelism = get_global_parallelism();
        (0..queries).step_by(capacity).try_for_each(|start| {
            let width = capacity.min(queries - start);
            let sites = sites.columns(start, width);
            let mut cross = cross.subcols_mut(0, width);
            cross.as_mut().par_col_iter_mut().with_min_len(stride).zip(sites.par_column_iter()).for_each(|(entries, query)| {
                iter::zip(entries.iter_mut(), self.sites.column_iter()).for_each(|(entry, known)| *entry = self.variance * correlation(self.kernel, &self.lengths, known, query));
            });
            let mut basis = design(&self.drift.exponents, &sites)?;
            let mut gap = MatMut::from_column_major_slice_mut(basis.as_mut_slice(), width, terms).transpose_mut();
            let mut means = means.subcols_mut(start, width);
            matmul(means.as_mut(), Accum::Replace, trend, gap.as_ref(), 1.0, parallelism);
            matmul(means.as_mut(), Accum::Add, self.weights.transpose(), cross.as_ref(), 1.0, parallelism);
            self.lower.solve_lower_triangular_in_place(cross.as_mut());
            self.upper.transpose().solve_lower_triangular_in_place(gap.as_mut());
            matmul(gap.as_mut(), Accum::Add, self.orthogonal.transpose(), cross.as_ref(), -1.0, parallelism);
            izip!(&mut variance.as_mut_slice()[start..start + width], cross.col_iter(), gap.col_iter()).for_each(|(variance, cross, gap)| {
                let known = cross.norm_l2();
                let drift = gap.norm_l2();
                *variance = drift.mul_add(drift, known.mul_add(-known, self.variance)).max(0.0);
            });
            Ok::<_, AnalysisError>(())
        })?;
        let noise = DVector::repeat(queries, self.nugget);
        Ok(means.row_iter().map(|mean| Prediction { mean: DVector::from_iterator(queries, mean.iter().copied()), variance: variance.clone(), noise: noise.clone(), freedom: f64::INFINITY }).collect())
    }
}
