use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;
use core::time::Duration;

use bounded_integer::BoundedU32;
use either::Either;
use itertools::Itertools as _;
use nalgebra::{DVector, Matrix};
use nlopt::{Algorithm, FailState, MObjFn, Nlopt, ObjFn, SuccessState, Target};
use nonempty_collections::NEVec;
use typed_floats::tf64::{NonNaNFinite, StrictlyPositiveFinite};
use validated::Validated;

use crate::{Input, OptimizeError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Relation {
    Inequality,
    Equality,
}

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(validate(predicate = |maxtime| !maxtime.is_zero()), derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord))]
pub struct Maxtime(Duration);

#[derive(derive_more::Debug, Clone)]
pub struct Constraint<'function> {
    pub relation: Relation,
    pub tolerances: NEVec<Option<StrictlyPositiveFinite>>,
    #[debug(skip)]
    pub evaluate: &'function (dyn MObjFn<()> + Sync),
}

#[derive(Debug, Clone)]
pub struct Optimizer {
    pub algorithm: Algorithm,
    pub maxeval: BoundedU32<1, { i32::MAX.cast_unsigned() }>,
    pub maxtime: Option<Maxtime> = None,
    pub ftol_rel: Option<StrictlyPositiveFinite> = None,
    pub ftol_abs: Option<StrictlyPositiveFinite> = None,
    pub xtol_rel: Option<StrictlyPositiveFinite> = None,
    pub xtol_abs: Option<DVector<StrictlyPositiveFinite>> = None,
    pub population: Option<NonZero<u16>> = None,
    pub vector_storage: Option<NonZero<u16>> = None,
}

#[derive(Debug, Clone)]
pub struct Settings<'problem> {
    pub optimizer: Optimizer,
    pub seed: u32,
    pub local_optimizer: Option<Optimizer> = None,
    pub stopval: Option<NonNaNFinite> = None,
    pub initial_step: Option<DVector<f64>> = None,
    pub constraints: Vec<Constraint<'problem>> = Vec::new(),
}

#[derive(Debug, Clone)]
pub struct Solution {
    pub point: DVector<f64>,
    pub objective: f64,
    pub status: SuccessState,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Settings<'_> {
    pub fn optimize<F, E>(
        &self,
        bounds: impl IntoIterator<Item = RangeInclusive<f64>>,
        start: DVector<f64>,
        target: Target,
        mut evaluate_objective: F,
    ) -> Result<Solution, Either<E, NEVec<OptimizeError>>>
    where
        F: FnMut(&[f64], Option<&mut [f64]>) -> Result<f64, E>,
    {
        let bounds = bounds.into_iter().collect::<Vec<_>>();
        let dimensions = bounds.len();
        let valid = |range: &RangeInclusive<f64>| !range.is_empty() && range.start < f64::INFINITY && range.last > f64::NEG_INFINITY;
        let extents = [
            (Input::Start, Some(start.len())),
            (Input::InitialStep, self.initial_step.as_ref().map(Matrix::len)),
            (Input::XtolAbs, self.optimizer.xtol_abs.as_ref().map(Matrix::len)),
            (Input::LocalXtolAbs, self.local_optimizer.as_ref().and_then(|local| local.xtol_abs.as_ref()).map(Matrix::len)),
        ]
        .into_iter()
        .filter_map(|(input, length)| length.map(|length| input.extent(dimensions, length)));
        iter::chain([(1..=u32::MAX as usize).contains(&dimensions).ok_or(OptimizeError::Variables { count: dimensions })], extents)
            .chain(bounds.iter().positions(|range| !valid(range)).map(|index| Err(OptimizeError::Entry { input: Input::Bounds, index })))
            .chain(
                start
                    .iter()
                    .enumerate()
                    .positions(|(index, value)| !value.is_finite() || bounds.get(index).is_some_and(|range| valid(range) && !range.contains(value)))
                    .map(|index| Err(OptimizeError::Entry { input: Input::Start, index })),
            )
            .chain(self.initial_step.iter().flatten().positions(|&step| !step.is_finite() || step == 0.0).map(|index| Err(OptimizeError::Entry { input: Input::InitialStep, index })))
            .collect::<Validated<(), _>>()
            .ok()
            .map_err(Either::Right)?;
        let mut values = Vec::new();
        let solution = match bounds.iter().find(|range| range.start < range.last) {
            Some(_) => self.search(&bounds, start, target, evaluate_objective, &mut values)?,
            None => {
                let objective = evaluate_objective(start.as_slice(), None).map_err(Either::Left)?;
                Solution { point: start, objective, status: SuccessState::Success }
            }
        };
        match solution {
            Solution { point, objective, .. } if !objective.is_finite() || iter::zip(&point, &bounds).any(|(coordinate, range)| !coordinate.is_finite() || !range.contains(coordinate)) =>
                Err(Either::Right(OptimizeError::Nonlinear { point, objective, termination: None }.into())),
            solution => self
                .constraints
                .iter()
                .enumerate()
                .find_map(|(constraint, Constraint { relation, tolerances, evaluate })| {
                    values.clear();
                    values.resize(tolerances.len().get(), f64::NAN);
                    evaluate(&mut values, solution.point.as_slice(), None, &mut ());
                    let residual = match relation {
                        Relation::Inequality => core::convert::identity::<f64>,
                        Relation::Equality => f64::abs,
                    };
                    iter::zip(&values, tolerances).enumerate().find_map(|(row, (&value, tolerance))| {
                        let tolerance = tolerance.map_or_default(f64::from);
                        (!value.is_finite() || residual(value) > tolerance).then_some(OptimizeError::ConstraintViolation { constraint, row, value, tolerance })
                    })
                })
                .map_or(Ok(solution), |error| Err(Either::Right(error.into()))),
        }
    }

    fn search<F, E>(&self, bounds: &[RangeInclusive<f64>], mut point: DVector<f64>, target: Target, objective: F, values: &mut Vec<f64>) -> Result<Solution, Either<E, NEVec<OptimizeError>>>
    where F: FnMut(&[f64], Option<&mut [f64]>) -> Result<f64, E> {
        fn configure<O, U>(nlopt: &mut Nlopt<O, U>, optimizer: &Optimizer, values: &mut Vec<f64>) -> Result<(), FailState>
        where O: ObjFn<U> {
            nlopt.set_maxeval(optimizer.maxeval.get())?;
            nlopt.set_maxtime(optimizer.maxtime.map_or_default(|maxtime| maxtime.into_inner().as_secs_f64()))?;
            nlopt.set_ftol_rel(optimizer.ftol_rel.map_or_default(f64::from))?;
            nlopt.set_ftol_abs(optimizer.ftol_abs.map_or_default(f64::from))?;
            nlopt.set_xtol_rel(optimizer.xtol_rel.map_or_default(f64::from))?;
            optimizer
                .xtol_abs
                .as_ref()
                .map(|xtol_abs| {
                    values.clear();
                    values.extend(xtol_abs.iter().copied().map(f64::from));
                    nlopt.set_xtol_abs(values)
                })
                .transpose()?;
            optimizer.population.map(|population| nlopt.set_population(NonZero::<usize>::from(population).get())).transpose()?;
            nlopt.set_vector_storage(optimizer.vector_storage.map(|storage| NonZero::<usize>::from(storage).get())).map(drop)
        }
        values.extend(bounds.iter().map(|range| range.start));
        let worst = match target {
            Target::Minimize => f64::INFINITY,
            Target::Maximize => f64::NEG_INFINITY,
        };
        let algorithm = self.optimizer.algorithm;
        let mut nlopt = Nlopt::new(
            algorithm,
            bounds.len(),
            |candidate: &[f64], mut slot: Option<&mut [f64]>, (objective, failure, observed): &mut (F, Option<E>, bool)| {
                slot.as_deref_mut().into_iter().for_each(|gradient| gradient.fill(f64::NAN));
                let result = (failure.is_none() && candidate.iter().all(|value| value.is_finite())).then(|| objective(candidate, slot.as_deref_mut()));
                match result {
                    Some(Ok(value)) if value.is_finite() && slot.as_deref().is_none_or(|gradient| gradient.iter().all(|slope| slope.is_finite())) => {
                        *observed = true;
                        value
                    }
                    invalid => {
                        *failure = failure.take().or_else(|| invalid.and_then(Result::err));
                        slot.into_iter().for_each(|gradient| gradient.fill(0.0));
                        worst
                    }
                }
            },
            target,
            (objective, None, false),
        );
        let reject = |method, state| Either::Right(OptimizeError::Algorithm { algorithm: method, state }.into());
        (try {
            nlopt.set_lower_bounds(values)?;
            values.clear();
            values.extend(bounds.iter().map(|range| range.last));
            nlopt.set_upper_bounds(values)?;
            configure(&mut nlopt, &self.optimizer, values)?;
            self.stopval.map(|stopval| nlopt.set_stopval(stopval.get())).transpose()?;
            self.initial_step.as_ref().map(|initial_step| nlopt.set_initial_step(initial_step.as_slice())).transpose()?;
        })
        .map_err(|state| reject(algorithm, state))?;
        self.local_optimizer
            .as_ref()
            .map(|local| {
                let mut local_optimizer = nlopt.get_local_optimizer(local.algorithm);
                configure(&mut local_optimizer, local, values).and_then(|()| nlopt.set_local_optimizer(local_optimizer)).map_err(|state| reject(local.algorithm, state))
            })
            .transpose()?;
        self.constraints.iter().enumerate().try_for_each(|(constraint, Constraint { relation, tolerances, evaluate })| {
            values.clear();
            values.extend(tolerances.iter().map(|tolerance| tolerance.map_or_default(f64::from)));
            match relation {
                Relation::Inequality => nlopt.add_inequality_mconstraint(values.len(), *evaluate, (), values),
                Relation::Equality => nlopt.add_equality_mconstraint(values.len(), *evaluate, (), values),
            }
            .map(drop)
            .map_err(|state| Either::Right(OptimizeError::Constraint { constraint, state }.into()))
        })?;
        Nlopt::<fn(&[f64], Option<&mut [f64]>, &mut ()) -> f64, ()>::srand_seed(Some(u64::from(self.seed)));
        let outcome = nlopt.optimize(point.as_mut_slice());
        match (outcome, nlopt.recover_user_data()) {
            (_, (_, Some(failure), _)) => Err(Either::Left(failure)),
            (Err((state @ (FailState::InvalidArgs | FailState::OutOfMemory), _)), _) => Err(reject(algorithm, state)),
            (Err((state, value)), _) => Err(Either::Right(OptimizeError::Nonlinear { point, objective: value, termination: Some(state) }.into())),
            (Ok((..)), (_, None, false)) => Err(Either::Right(OptimizeError::Nonlinear { point, objective: worst, termination: None }.into())),
            (Ok((status, value)), _) => Ok(Solution { point, objective: value, status }),
        }
    }
}
