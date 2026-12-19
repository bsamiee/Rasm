use core::iter;

use basin::{
    BoundedFiniteDiff, BoxBounds, ConstraintDescription, ConstraintSet, ConstraintSolveError, Constraints, Executor, Jacobian, Method, Residual, RobustLeastSquares, TerminationReport,
    TrustRegionReflective,
};
use itertools::{Itertools as _, izip};
use nalgebra::{DMatrix, DMatrixView, DVector, DVectorView};
use nonempty_collections::{NEBTreeMap, NEVec};
use num_dual::{DualDVec64, DualNum, gradient, jacobian};
use rasm_stats::Bounds;
use rayon::iter::{Either, ParallelIterator as _};
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use super::least_squares::{Solution, refused_slopes, robust, scaled, scales, solve};
use super::{Estimate, EstimationError, Loss, Options};
use crate::roots::SearchControl;
use crate::{AnalysisError, Input, Observations};

pub trait Model: Sync {
    fn evaluate<D>(&self, site: DVectorView<'_, D>, parameters: DVectorView<'_, D>) -> D
    where D: DualNum<Primitive = f64>;
}

pub trait Separable: Sync {
    fn terms(&self) -> usize;

    fn basis<D>(&self, site: DVectorView<'_, D>, shape: DVectorView<'_, D>, term: usize) -> D
    where D: DualNum<Primitive = f64>;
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
    pub failures: Vec<EstimationError>,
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

struct Search<'bounds, R, J> {
    residual: R,
    jacobian: J,
    lower: &'bounds DVector<f64>,
    upper: &'bounds DVector<f64>,
}

impl<R, J> Residual for Search<'_, R, J>
where R: Fn(&DVector<f64>) -> Result<DVector<f64>, EstimationError>
{
    type Param = DVector<f64>;
    type Output = DVector<f64>;
    type Error = EstimationError;

    fn residual(&self, param: &DVector<f64>) -> Result<DVector<f64>, EstimationError> { (self.residual)(param) }
}

impl<R, J> Jacobian for Search<'_, R, J>
where
    R: Fn(&DVector<f64>) -> Result<DVector<f64>, EstimationError>,
    J: Fn(&DVector<f64>) -> Result<(DVector<f64>, DMatrix<f64>), EstimationError>,
{
    type Jacobian = DMatrix<f64>;

    fn jacobian(&self, param: &DVector<f64>) -> Result<DMatrix<f64>, EstimationError> { self.residual_and_jacobian(param).map(|(_, slopes)| slopes) }

    fn residual_and_jacobian(&self, param: &DVector<f64>) -> Result<(DVector<f64>, DMatrix<f64>), EstimationError> { (self.jacobian)(param) }
}

impl<R, J> Constraints for Search<'_, R, J> {
    type Set = ConstraintSet<BoxBounds<DVector<f64>>>;

    fn constraints(&self) -> <Self::Set as ConstraintDescription>::Borrowed<'_> { ConstraintSet::new().with_bounds(BoxBounds::new(Some(self.lower), Some(self.upper))) }
}

pub(super) fn single_response(observations: &Observations) -> Result<(), EstimationError> {
    let found = observations.values.nrows();
    (found == 1).ok_or(AnalysisError::Shape { input: Input::Responses, expected: 1, found }.into())
}

fn residuals<'call, M, D>(model: &'call M, sites: &'call DMatrix<D>, values: &'call DMatrix<f64>, scales: &'call DVector<f64>, parameters: DVectorView<'call, D>) -> impl ExactSizeIterator<Item = D>
where
    M: Model,
    D: DualNum<Primitive = f64>,
{
    izip!(sites.column_iter(), values.iter(), scales.iter()).map(move |(site, value, &scale)| model.evaluate(site, parameters.as_view()).mul_add(D::from(scale), D::from(-value * scale)))
}

fn bounds<K>(space: &NEBTreeMap<K, Bounds>) -> [DVector<f64>; 2] {
    let (lower, upper): (Vec<_>, Vec<_>) = space.values().into_iter().map(|bounds| (bounds.start, bounds.last)).unzip();
    [DVector::from_vec(lower), DVector::from_vec(upper)]
}

fn minima<K, R, J>(
    space: &NEBTreeMap<K, Bounds>,
    [lower, upper]: &[DVector<f64>; 2],
    starts: DMatrixView<'_, f64>,
    options: Options,
    residual: &R,
    jacobian: &J,
) -> Result<(NEVec<Minimum>, Vec<EstimationError>), NEVec<EstimationError>>
where
    K: Sync,
    R: Fn(&DVector<f64>) -> Result<DVector<f64>, EstimationError> + Sync,
    J: Fn(&DVector<f64>) -> Result<(DVector<f64>, DMatrix<f64>), EstimationError> + Sync,
{
    let dimensions = space.len().get();
    iter::once((starts.nrows() == dimensions).ok_or(AnalysisError::Shape { input: Input::Starts, expected: dimensions, found: starts.nrows() }))
        .chain(starts.column_iter().flat_map(|start| {
            iter::zip(start, space.values()).enumerate().filter(|&(_, (at, bounds))| !bounds.contains(at)).map(|(dimension, (&at, _))| Err(AnalysisError::Outside { dimension, at }))
        }))
        .map(|check| check.map_err(EstimationError::from))
        .collect::<Validated<(), _>>()
        .ok()?;
    let (function, scale) = options.loss.function();
    let (failed, solved): (Vec<_>, Vec<_>) = starts
        .par_column_iter()
        .map(|start| {
            let search = Search { residual, jacobian, lower, upper };
            Executor::from_start(
                RobustLeastSquares::new(search, function).with_scale(scale),
                TrustRegionReflective::new().with_relative_cost_change_tolerance(options.tolerance.get()),
                start.into_owned(),
            )
            .max_iter(options.steps.get())
            .run()
            .map_err(|failure| match failure {
                ConstraintSolveError::Evaluation(error) => error,
                source => EstimationError::Search(Box::new(source)),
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
        None => Err(NEVec::try_from_vec(failed).unwrap_or_else(|| EstimationError::from(AnalysisError::Shape { input: Input::Starts, expected: 1, found: 0 }).into())),
    }
}

fn differentiation<'call, M>(model: &'call M, observations: &'call Observations, scales: &'call DVector<f64>) -> impl Fn(&DVector<f64>) -> (DVector<f64>, DMatrix<f64>) + Sync + 'call
where M: Model {
    let sites = observations.sites.map(DualDVec64::from_re);
    move |point| jacobian(|parameters: DVector<DualDVec64>| DVector::from_iterator(scales.len(), residuals(model, &sites, &observations.values, scales, parameters.as_view())), point)
}

fn linearized((weighted, slopes): (DVector<f64>, DMatrix<f64>), options: Options, point: &DVector<f64>, hooks: SearchControl<'_>) -> Result<Estimate, NEVec<EstimationError>> {
    weighted.iter().positions(|residual| !residual.is_finite()).map(|index| Err(EstimationError::Model { point: index })).chain(refused_slopes(&slopes)).collect::<Validated<(), _>>().ok()?;
    let reweights = weighted.map(|residual| options.loss.reweight(residual));
    let target = DMatrix::from_iterator(weighted.len(), 1, iter::zip(weighted.iter(), reweights.iter()).map(|(residual, weight)| -residual * weight));
    solve(&scaled(&slopes, &reweights), &target, options.regularization, Some(point), hooks).map(Solution::estimate).map_err(NEVec::from)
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
    hooks: SearchControl<'_>,
) -> Result<Fit, NEVec<EstimationError>>
where
    K: Sync,
    M: Model,
{
    [single_response(observations), observations.determines(space.len().get()).map_err(EstimationError::from)].into_iter().collect::<Validated<(), _>>().ok()?;
    let scales = scales(observations);
    let derivatives = differentiation(model, observations, &scales);
    let finite = |values: &DVector<f64>| values.iter().position(|entry| !entry.is_finite()).map_or(Ok(()), |point| Err(EstimationError::Model { point }));
    let residual = |point: &DVector<f64>| {
        let values = DVector::from_iterator(scales.len(), residuals(model, &observations.sites, &observations.values, &scales, point.as_view()));
        finite(&values).map(|()| values)
    };
    let (distinct, failures) = minima(space, &bounds(space), starts, options, &residual, &|point: &DVector<f64>| {
        let (values, slopes) = derivatives(point);
        finite(&values)?;
        refused_slopes(&slopes).next().transpose()?;
        Ok((values, slopes))
    })?;
    let point = &distinct.first().point;
    Ok(Fit { estimate: linearized(derivatives(point), options, point, hooks)?, active: active(space, point), minima: distinct, failures })
}

pub fn separable<K, S>(
    model: &S,
    observations: &Observations,
    space: &NEBTreeMap<K, Bounds>,
    starts: DMatrixView<'_, f64>,
    options: Options,
    hooks: SearchControl<'_>,
) -> Result<Fit, NEVec<EstimationError>>
where
    K: Sync,
    S: Separable,
{
    let (shapes, points) = (space.len().get(), observations.sites.ncols());
    [single_response(observations), observations.determines(shapes.saturating_add(model.terms())).map_err(EstimationError::from)].into_iter().collect::<Validated<(), _>>().ok()?;
    let scales = scales(observations);
    let target = DMatrix::from_fn(points, 1, |point, _| observations.values[(0, point)] * scales[point]);
    let projected = |shape: DVectorView<'_, f64>| {
        let basis = DMatrix::from_fn(points, model.terms(), |point, term| model.basis(observations.sites.column(point), shape.as_view(), term) * scales[point]);
        refused_slopes(&basis).next().transpose()?;
        robust(&basis, &target, options, hooks).map(|solved| (basis, solved.parameters, solved.lambda))
    };
    let (function, scale) = options.loss.function();
    let rooted = |residual: f64| residual.signum() * (2.0 * function.evaluate_scaled(residual, scale).value).sqrt();
    let residual = |shape: &DVector<f64>| {
        let (basis, coefficients, lambda) = projected(shape.as_view())?;
        let lack = basis * &coefficients - &target;
        lack.iter().position(|residual| !residual.is_finite()).map_or_else(
            || Ok(DVector::from_iterator(points + coefficients.len(), lack.iter().copied().map(rooted).chain(coefficients.iter().map(|coefficient| lambda.sqrt() * coefficient)))),
            |point| Err(EstimationError::Model { point }),
        )
    };
    let box_bounds = bounds(space);
    let [lower, upper] = &box_bounds;
    let profile = BoundedFiniteDiff::new(Search { residual: &residual, jacobian: (), lower, upper }, lower.clone(), upper.clone()).jacobian_method(Method::Central);
    let jacobian = |shape: &DVector<f64>| {
        let (values, derivatives) = profile.residual_and_jacobian(shape)?;
        refused_slopes(&derivatives).next().transpose()?;
        Ok((values, derivatives))
    };
    let (distinct, failures) = minima(space, &box_bounds, starts, Options { loss: Loss::Squared, ..options }, &residual, &jacobian)?;
    let shape = &distinct.first().point;
    let (_, coefficients, _) = projected(shape.as_view())?;
    let joint = DVector::from_iterator(shapes + coefficients.len(), iter::chain(shape.iter(), coefficients.iter()).copied());
    let linearization = differentiation(&Joint { separable: model, shapes }, observations, &scales)(&joint);
    Ok(Fit { estimate: linearized(linearization, options, &joint, hooks)?, active: active(space, shape), minima: distinct, failures })
}

pub fn log_density<'call, M>(model: &'call M, observations: &'call Observations, sigma: StrictlyPositiveFinite) -> Result<impl Fn(&[f64], &mut [f64]) -> f64 + Sync + 'call, EstimationError>
where M: Model {
    single_response(observations)?;
    let (scales, precision) = (scales(observations), sigma.get().powi(-2));
    let sites = observations.sites.map(DualDVec64::from_re);
    Ok(move |point: &[f64], slot: &mut [f64]| {
        let (value, slope) = gradient(
            |parameters: DVector<DualDVec64>| residuals(model, &sites, &observations.values, &scales, parameters.as_view()).map(|residual| residual.powi(2)).sum::<DualDVec64>(),
            &DVector::from_column_slice(point),
        );
        slot.copy_from_slice((slope * (-0.5 * precision)).as_slice());
        value * precision * -0.5
    })
}
