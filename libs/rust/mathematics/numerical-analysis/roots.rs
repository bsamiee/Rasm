use core::iter;
use core::num::NonZero;
use core::ops::ControlFlow;
use core::range::RangeInclusive;

use basin::{BoxBounds, Brent, CancellationToken, Constrained, ConstraintSet, ConstraintSolveError, CostFunction, ObservationEvent, ObserverMode, PointState, RootError, Toms748Root};
use faer::MatRef;
use faer::linalg::evd::EvdError;
use itertools::Itertools as _;
use nalgebra::linalg::balancing::balance_parlett_reinsch;
use nalgebra::{DMatrix, DVector, DVectorView, Point1};
use nonempty_collections::NEVec;
use num_complex::Complex;
use num_dual::{Dual, DualDVec64, DualNum, DualStruct, implicit_derivative, jacobian};
use rasm_stats::Bounds;
use rayon::iter::{IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _, once};
use rayon::slice::ParallelSlice as _;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::errors::{AnalysisError, Input, RootSource, refused_sites};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, almost::F64_TOLERANCE);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(derive_more::Debug, Clone, Copy, Default)]
pub struct SearchControl<'search> {
    pub cancellation: Option<&'search CancellationToken>,
    #[debug(skip)]
    pub observer: Option<&'search (dyn Fn() -> (Box<dyn FnMut(&PointState<f64>, &Brent, ObservationEvent<'_>)>, ObserverMode) + Sync)>,
}

struct Equation<F>(F);

impl<F> CostFunction for Equation<F>
where F: Fn(f64) -> Result<f64, AnalysisError>
{
    type Param = f64;
    type Output = f64;
    type Error = AnalysisError;

    fn cost(&self, param: &f64) -> Result<f64, AnalysisError> { finite((self.0)(*param)?, *param) }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Root {
    pub value: Complex<f64>,
    pub error: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Newton {
    pub tolerance: StrictlyPositiveFinite = TOLERANCE,
    pub limit: NonZero<usize> = NonZero::new(50).unwrap(),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BRACKETS]

pub fn bracketed<F>(function: F, interval: Bounds, steps: NonZero<usize>, tolerance: Option<StrictlyPositiveFinite>, hooks: SearchControl<'_>) -> Result<Vec<f64>, NEVec<AnalysisError>>
where F: Fn(f64) -> f64 + Sync {
    fn pole_free<T>(outcome: Result<T, AnalysisError>) -> Result<Option<T>, AnalysisError> {
        match outcome {
            Ok(root) => Ok(Some(root)),
            Err(AnalysisError::Function { .. }) => Ok(None),
            Err(error) => Err(error),
        }
    }

    let count = steps.get() as f64;
    let nodes = (0..steps.get())
        .into_par_iter()
        .map(|step| Point1::new(interval.start).lerp(&Point1::new(interval.last), step as f64 / count).x)
        .chain(once(interval.last))
        .map(|at| finite(function(at), at).map(|value| (at, value)))
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;

    let solve = |(start, low): (f64, f64), (last, high): (f64, f64), bound: f64| {
        let bracket = RangeInclusive { start, last };
        let found = Toms748Root::new(start, last)
            .with_absolute_position_tolerance(tolerance.map_or_else(|| resolution(bracket), f64::from))
            .solve(|at| match at {
                _ if at.to_bits() == start.to_bits() => Ok(low),
                _ if at.to_bits() == last.to_bits() => Ok(high),
                at => finite(function(at), at),
            })
            .map_err(|error| match error {
                RootError::Evaluation(error) => error,
                source => AnalysisError::Root { bracket, source: RootSource::Bracket(Box::new(source)) },
            })
            .and_then(|result| result.converged().then(|| (result.root(), result.value())).ok_or(AnalysisError::NoConvergence));
        pole_free(found).map(|found| found.and_then(|(at, value)| (value.abs() <= bound).then_some(at)))
    };
    let tangent = |[below, (_, middle), above]: [(f64, f64); 3]| {
        let bracket = RangeInclusive { start: below.0, last: above.0 };
        let found = Bounds::try_new(bracket)
            .map_err(|source| AnalysisError::Root { bracket, source: RootSource::Bounds(source) })
            .and_then(|bounds| minimum(|at| Ok(function(at).abs()), bounds, TOLERANCE, hooks))
            .and_then(|(at, least)| finite(function(at), at).map(|value| (at, value, least)));
        let reach = below.1.abs().max(above.1.abs());
        match pole_free(found) {
            Ok(Some((at, value, _))) if value.is_sign_negative() != middle.is_sign_negative() =>
                [(below, (at, value)), ((at, value), above)].into_iter().filter_map(|(low, high)| solve(low, high, reach).transpose()).collect(),
            Ok(Some((at, _, least))) if least <= almost::F64_TOLERANCE * reach => vec![Ok(at)],
            Ok(Some(_) | None) => Vec::new(),
            Err(error) => vec![Err(error)],
        }
    };

    nodes
        .par_iter()
        .filter(|&&(_, value)| value == 0.0)
        .map(|&(at, _)| Ok(at))
        .chain(nodes.par_array_windows().filter_map(|&[below, above]| {
            (below.1 != 0.0 && above.1 != 0.0 && below.1.is_sign_negative() != above.1.is_sign_negative()).then(|| solve(below, above, below.1.abs().max(above.1.abs())).transpose()).flatten()
        }))
        .chain(
            nodes
                .par_array_windows()
                .filter(|&&[(_, before), (_, value), (_, after)]| {
                    value != 0.0 && value.is_sign_negative() == before.is_sign_negative() && value.is_sign_negative() == after.is_sign_negative() && value.abs() <= before.abs().min(after.abs())
                })
                .flat_map_iter(|&neighbors| tangent(neighbors)),
        )
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map(|roots| roots.into_iter().sorted_by(f64::total_cmp).dedup_by(|&left, &right| almost::equal(left, right)).collect())
}

pub fn minimum<F>(cost: F, interval: Bounds, tolerance: StrictlyPositiveFinite, SearchControl { cancellation, observer }: SearchControl<'_>) -> Result<(f64, f64), AnalysisError>
where F: Fn(f64) -> Result<f64, AnalysisError> {
    let bracket = *interval;
    let problem = Constrained::new(Equation(cost), ConstraintSet::new().with_bounds(BoxBounds::new(Some(interval.start), Some(interval.last))));
    let search = Brent::new().with_relative_position_tolerance(tolerance.get()).with_absolute_position_tolerance(resolution(bracket));
    let executor = cancellation
        .cloned()
        .into_iter()
        .fold(basin::Executor::new(problem, search, PointState::new(f64::midpoint(interval.start, interval.last))).into_local(), basin::Executor::with_cancellation_token);
    observer
        .into_iter()
        .map(|factory| factory())
        .fold(executor, |executor, (observer, mode)| executor.observe_solver(observer, mode))
        .run()
        .map_err(|error| match error {
            ConstraintSolveError::Evaluation(error) => error,
            source => AnalysisError::Root { bracket, source: RootSource::Basin(Box::new(source)) },
        })
        .and_then(|result| {
            let incumbent = result.state.best().map(|(&param, least)| (param, least));
            match (result.report.termination.is_converged(), incumbent) {
                (true, Some(found)) => Ok(found),
                (true, None) | (false, _) => Err(AnalysisError::SearchStopped { bracket, report: result.report }),
            }
        })
}

fn finite(value: f64, at: f64) -> Result<f64, AnalysisError> { value.is_finite().ok_or_else(|| AnalysisError::Function { interval: vec![RangeInclusive { start: at, last: at }] }).map(|()| value) }

fn resolution(bracket: RangeInclusive<f64>) -> f64 { (f64::EPSILON * bracket.start.abs().max(bracket.last.abs())).max(f64::MIN_POSITIVE * f64::EPSILON).next_up() }

// --- [POLYNOMIALS]

pub fn polynomial(coefficients: &[f64]) -> Result<Vec<Root>, NEVec<AnalysisError>> {
    let origin = coefficients.iter().position(|&coefficient| coefficient != 0.0).ok_or(AnalysisError::Zero)?;
    let highest = coefficients.iter().rposition(|&coefficient| coefficient != 0.0).unwrap_or(origin);
    let significant = &coefficients[origin..=highest];
    let leading = coefficients[highest];
    significant
        .iter()
        .enumerate()
        .filter(|&(_, coefficient)| !(-coefficient / leading).is_finite())
        .map(|(index, &coefficient)| Err(AnalysisError::Coefficient { index: origin + index, coefficient, leading }))
        .collect::<Validated<(), _>>()
        .ok()?;

    let degree = significant.len() - 1;
    let largest = DVectorView::from_slice(significant, significant.len()).amax();
    let scale = (largest / leading.abs()).log2().ceil().min(f64::from(f64::MAX_EXP) - 1.0).exp2();
    let mut companion =
        DMatrix::from_fn(degree, degree, |row, column| row.checked_sub(1).map_or_else(|| -significant[degree - column - 1] / leading, |previous| f64::from(previous == column)) / scale);
    balance_parlett_reinsch(&mut companion);

    let order = degree as f64;
    let horner =
        |at: Complex<f64>| significant.iter().rev().fold((Complex::<f64>::ZERO, Complex::<f64>::ZERO), |(value, slope), &coefficient| (value * at + coefficient / largest, slope * at + value));
    let roots = MatRef::from_column_major_slice(companion.as_slice(), degree, degree).eigenvalues().map_err(|EvdError::NoConvergence| NEVec::from(AnalysisError::NoConvergence))?;
    Ok(roots
        .into_iter()
        .map(|root| {
            let polished = (0..2).fold(root * scale, |at, _| {
                let (value, slope) = horner(at);
                Some(at - value / slope).filter(|next| next.is_finite()).unwrap_or(at)
            });
            let (value, slope) = horner(polished);
            let error = (order * value.norm() / slope.norm()).max(f64::EPSILON * polished.norm());
            Root { value: polished, error: Some(error).filter(|error| error.is_finite()).unwrap_or_else(|| almost::F64_TOLERANCE * polished.norm()) }
        })
        .chain(iter::repeat_n(Root { value: Complex::ZERO, error: 0.0 }, origin))
        .collect())
}

pub fn real(coefficients: &[f64], interval: RangeInclusive<f64>) -> Result<Vec<f64>, NEVec<AnalysisError>> {
    polynomial(coefficients).map(|roots| {
        roots
            .into_iter()
            .filter(|&Root { value, error }| value.im.abs() <= error && RangeInclusive { start: interval.start - error, last: interval.last + error }.contains(&value.re))
            .map(|Root { value, .. }| value.re.clamp(interval.start, interval.last))
            .sorted_by(f64::total_cmp)
            .dedup_by(|&left, &right| almost::equal(left, right))
            .collect()
    })
}

// --- [SYSTEMS]

pub fn system<F>(equations: F, start: DVector<f64>, newton: Newton) -> Result<DVector<f64>, AnalysisError>
where F: Fn(DVector<DualDVec64>) -> DVector<DualDVec64> {
    fn magnitude(values: impl Iterator<Item = f64>) -> f64 { values.map(f64::abs).fold(0.0_f64, f64::maximum) }
    let finite = |point: &DVector<f64>| refused_sites(point, |coordinate: &f64| coordinate.is_finite()).collect::<Result<(), _>>();
    finite(&start)?;
    let dimensions = start.len();
    let tolerance = newton.tolerance.get();
    let evaluate = |point: DVector<DualDVec64>| {
        let values = equations(point);
        (values.len() == dimensions).ok_or(AnalysisError::Shape { input: Input::Equations, expected: dimensions, found: values.len() }).map(|()| values)
    };
    let dampings = iter::successors(Some(1.0_f64), |&damping| Some(damping / 2.0).filter(|&next| next >= f64::EPSILON));
    let residual = |point: &DVector<f64>| evaluate(point.map(DualDVec64::from_re)).map(|values| magnitude(values.iter().map(|value| value.re)));
    let improving = |trial, current| residual(&trial).map(|next| (next < current).then_some(trial)).transpose();
    (0..newton.limit.get())
        .try_fold(start, |point, _| {
            let (mut direction, slopes) = jacobian(evaluate, &point).map_or_else(|error| ControlFlow::Break(Err(error)), ControlFlow::Continue)?;
            let current = magnitude(direction.iter().copied());
            match current {
                _ if current <= tolerance => ControlFlow::Break(Ok(point)),
                _ if current.is_finite() && slopes.iter().all(|slope| slope.is_finite()) && slopes.lu().solve_mut(&mut direction) => dampings
                    .clone()
                    .map(|damping| &point - &direction * damping)
                    .filter(|trial| trial.iter().copied().all(f64::is_finite))
                    .find_map(|trial| improving(trial, current))
                    .unwrap_or(Err(AnalysisError::System { residual: current, point }))
                    .map_or_else(|error| ControlFlow::Break(Err(error)), ControlFlow::Continue),
                _ => ControlFlow::Break(Err(AnalysisError::System { residual: current, point })),
            }
        })
        .map_continue(|point| match residual(&point)? {
            current if current <= tolerance => Ok(point),
            found => Err(AnalysisError::System { residual: found, point }),
        })
        .into_value()
}

// --- [SENSITIVITY]

pub fn sensitivity<G, D, A>(equation: G, finite: impl Fn(&D) -> bool, roots: &[f64], parameters: &A::Inner) -> Result<Vec<D>, NEVec<AnalysisError>>
where
    G: Fn(Dual<D>, &A) -> Dual<D>,
    D: DualNum<Primitive = f64>,
    A: DualStruct,
{
    roots
        .iter()
        .map(|&root| {
            let derived = implicit_derivative::<_, D, A>(&equation, root, parameters);
            finite(&derived).ok_or(AnalysisError::Tangent { root }).map(|()| derived)
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
}
