use core::iter;
use core::num::NonZero;
use core::time::Duration;

use bounded_integer::BoundedU32;
use either::Either;
use itertools::Itertools as _;
use nalgebra::{DVector, Matrix};
use nlopt::{Algorithm, FailState, MObjFn, Nlopt, ObjFn, OptResult, SuccessState, Target};
use nonempty_collections::{NEBTreeMap, NEVec};
use rasm_stats::Bounds;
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
    pub fn optimize<K, F, E>(&self, space: &NEBTreeMap<K, Bounds>, start: DVector<f64>, target: Target, objective: F) -> Result<Solution, Either<E, NEVec<OptimizeError>>>
    where F: FnMut(&[f64], Option<&mut [f64]>) -> Result<f64, E> {
        fn configure<O, U>(nlopt: &mut Nlopt<O, U>, optimizer: &Optimizer, values: &mut Vec<f64>) -> Result<(), FailState>
        where O: ObjFn<U> {
            let scalars = [
                (optimizer.maxtime.map(|maxtime| maxtime.into_inner().as_secs_f64()), Nlopt::set_maxtime as fn(&mut Nlopt<O, U>, f64) -> OptResult),
                (optimizer.ftol_rel.map(f64::from), Nlopt::set_ftol_rel),
                (optimizer.ftol_abs.map(f64::from), Nlopt::set_ftol_abs),
                (optimizer.xtol_rel.map(f64::from), Nlopt::set_xtol_rel),
            ];
            nlopt.set_maxeval(optimizer.maxeval.get())?;
            scalars.into_iter().try_for_each(|(value, set)| value.map(|value| set(nlopt, value)).transpose().map(drop))?;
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
        let dimensions = space.len().get();
        [
            (Input::Start, Some(start.len())),
            (Input::InitialStep, self.initial_step.as_ref().map(Matrix::len)),
            (Input::XtolAbs, self.optimizer.xtol_abs.as_ref().map(Matrix::len)),
            (Input::LocalXtolAbs, self.local_optimizer.as_ref().and_then(|local| local.xtol_abs.as_ref()).map(Matrix::len)),
        ]
        .into_iter()
        .filter_map(|(input, length)| length.map(|length| input.extent(dimensions, length)))
        .chain(iter::zip(space.values(), &start).positions(|(bounds, value)| !bounds.contains(value)).map(|index| Err(OptimizeError::Entry { input: Input::Start, index })))
        .chain(self.initial_step.iter().flatten().positions(|&step| !step.is_finite() || step == 0.0).map(|index| Err(OptimizeError::Entry { input: Input::InitialStep, index })))
        .collect::<Validated<(), _>>()
        .ok()
        .map_err(Either::Right)?;
        let mut values = space.values().into_iter().map(|bounds| bounds.start).collect::<Vec<_>>();
        let worst = match target {
            Target::Minimize => f64::INFINITY,
            Target::Maximize => f64::NEG_INFINITY,
        };
        let algorithm = self.optimizer.algorithm;
        let mut nlopt = Nlopt::new(
            algorithm,
            dimensions,
            |point: &[f64], mut slot: Option<&mut [f64]>, (objective, failure): &mut (F, Option<E>)| {
                let value = failure.is_none().then(|| objective(point, slot.as_deref_mut())).transpose().unwrap_or_else(|error| {
                    *failure = Some(error);
                    None
                });
                value.unwrap_or_else(|| {
                    slot.into_iter().for_each(|gradient| gradient.fill(0.0));
                    worst
                })
            },
            target,
            (objective, None),
        );
        let solved = try bikeshed Result<Solution, Either<E, OptimizeError>> {
            (try {
                nlopt.set_lower_bounds(&values)?;
                values.clear();
                values.extend(space.values().into_iter().map(|bounds| bounds.last));
                nlopt.set_upper_bounds(&values)?;
                configure(&mut nlopt, &self.optimizer, &mut values)?;
                self.stopval.map(|stopval| nlopt.set_stopval(stopval.get())).transpose()?;
                self.initial_step.as_ref().map(|initial_step| nlopt.set_initial_step(initial_step.as_slice())).transpose()?;
                self.local_optimizer
                    .as_ref()
                    .map(|local| {
                        let mut local_optimizer = nlopt.get_local_optimizer(local.algorithm);
                        configure(&mut local_optimizer, local, &mut values)?;
                        nlopt.set_local_optimizer(local_optimizer)
                    })
                    .transpose()?;
            })
            .map_err(|state| Either::Right(OptimizeError::Algorithm { algorithm, state }))?;
            self.constraints.iter().enumerate().try_for_each(|(constraint, Constraint { relation, tolerances, evaluate })| {
                values.clear();
                values.extend(tolerances.iter().map(|tolerance| tolerance.map_or_default(f64::from)));
                match relation {
                    Relation::Inequality => nlopt.add_inequality_mconstraint(values.len(), *evaluate, (), &values),
                    Relation::Equality => nlopt.add_equality_mconstraint(values.len(), *evaluate, (), &values),
                }
                .map(drop)
                .map_err(|state| Either::Right(OptimizeError::Constraint { constraint, state }))
            })?;
            Nlopt::<fn(&[f64], Option<&mut [f64]>, &mut ()) -> f64, ()>::srand_seed(Some(u64::from(self.seed)));
            let mut point = start;
            let outcome = nlopt.optimize(point.as_mut_slice());
            match (outcome, nlopt.recover_user_data().1) {
                (Err((state @ (FailState::InvalidArgs | FailState::OutOfMemory), _)), _) => Err(Either::Right(OptimizeError::Algorithm { algorithm, state })),
                (_, Some(failure)) => Err(Either::Left(failure)),
                (Err((state, value)), None) => Err(Either::Right(OptimizeError::Nonlinear { point, objective: value, termination: Some(state) })),
                (Ok((_, value)), None) if !value.is_finite() => Err(Either::Right(OptimizeError::Nonlinear { point, objective: value, termination: None })),
                (Ok((status, value)), None) => Ok(Solution { point, objective: value, status }),
            }?
        };
        solved.map_err(|failure| failure.map_right(NEVec::from))
    }
}
