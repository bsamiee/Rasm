use core::iter;
use core::range::RangeInclusive;

use good_lp::solvers::MipGapError;
use good_lp::{
    Constraint, DualValues as _, Expression, IntoAffineExpression, ProblemVariables, ResolutionError, Solution as _, SolutionStatus, SolutionWithDual, Solver, SolverModel, Variable, variable,
};
use itertools::{Itertools as _, izip};
use nalgebra::{DMatrix, DMatrixView, DVector, DVectorView};
use nonempty_collections::NEVec;
use validated::Validated;

use crate::{Input, OptimizeError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Integrality {
    Binary,
    Continuous,
}

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(
    validate(predicate = |coverage| coverage.start.is_finite() && coverage.start >= 0.0 && coverage.start <= coverage.last),
    derive(Debug, Clone, Copy, PartialEq, Deref)
)]
pub struct Coverage(RangeInclusive<f64>);

#[derive(Debug, Clone, Copy)]
pub struct Resource<'data> {
    pub demands: DMatrixView<'data, f64>,
    pub capacities: DVectorView<'data, f64>,
}

#[derive(Debug, Clone)]
pub struct Duals {
    pub capacities: DMatrix<f64>,
    pub coverage: DVector<f64>,
    pub constraints: Vec<f64>,
}

#[derive(Debug, Clone)]
pub struct Allocation {
    pub shares: DMatrix<f64>,
    pub objective: f64,
    pub status: SolutionStatus,
    pub duals: Option<Duals>,
    pub variables: Vec<f64>,
}

struct Coefficients<I>(I);

impl<I: Iterator<Item = (Variable, f64)>> IntoAffineExpression for Coefficients<I> {
    type Iter = I;

    fn linear_coefficients(self) -> I { self.0 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn allocation<S>(
    costs: DMatrixView<'_, f64>,
    resources: &[Resource<'_>],
    coverage: Coverage,
    integrality: Integrality,
    solver: S,
    model: impl FnOnce(&mut ProblemVariables, &DMatrix<Variable>) -> (Expression, Vec<Constraint>),
    configure: impl FnOnce(S::Model) -> Result<S::Model, MipGapError>,
) -> Result<Allocation, NEVec<OptimizeError>>
where
    S: Solver<Model: SolverModel<Error = ResolutionError, Solution: for<'solution> SolutionWithDual<'solution>>>,
{
    fn weighted<'term>(terms: impl Iterator<Item = (&'term f64, &'term bool, &'term Variable)>) -> impl IntoAffineExpression {
        Coefficients(terms.filter(|&(&weight, &permitted, _)| permitted && weight != 0.0).map(|(&weight, _, &share)| (share, weight)))
    }
    let (items, sites) = costs.shape();
    resources
        .iter()
        .enumerate()
        .flat_map(|(resource, Resource { demands, capacities })| {
            iter::chain(
                [
                    Input::DemandRows { resource }.extent(items, demands.nrows()),
                    Input::DemandColumns { resource }.extent(sites, demands.ncols()),
                    Input::Capacities { resource }.extent(sites, capacities.len()),
                ],
                capacities
                    .iter()
                    .positions(|&capacity| !(capacity.is_finite() || capacity == f64::INFINITY))
                    .map(move |index| Err(OptimizeError::Entry { input: Input::Capacities { resource }, index })),
            )
        })
        .collect::<Validated<(), _>>()
        .ok()?;
    let permitted = DMatrix::from_fn(items, sites, |item, site| costs[(item, site)].is_finite() && resources.iter().all(|resource| resource.demands[(item, site)].is_finite()));
    (coverage.start > 0.0)
        .then(|| permitted.row_iter().positions(|row| !row.iter().any(|&share| share)).map(|item| Err(OptimizeError::Item { item })).collect::<Validated<(), _>>().ok())
        .transpose()?;
    let mut variables = ProblemVariables::new();
    let shares = {
        let definition = match integrality {
            Integrality::Binary => variable().binary(),
            Integrality::Continuous => variable().bounds(0.0..=1.0),
        };
        DMatrix::from_vec(items, sites, variables.add_all(permitted.iter().map(|&permitted| definition.clone().max(u8::from(permitted)))))
    };
    let (mut objective, constraints) = model(&mut variables, &shares);
    let integer = variables.iter_variables_with_def().any(|(_, definition)| definition.is_integer());
    let added = variables.iter_variables_with_def().skip(shares.len()).map(|(added, _)| added).collect::<Box<[_]>>();
    objective.add_mul(1.0, weighted(izip!(costs, &permitted, &shares)));
    let mut problem = configure(variables.minimise(&objective).using(solver)).map_err(OptimizeError::from)?;
    let bounds = iter::zip(shares.row_iter(), permitted.row_iter())
        .map(|(row, permitted)| {
            let total = iter::zip(&row, &permitted).filter_map(|(&share, &permitted)| permitted.then_some(share)).sum::<Expression>();
            match coverage.last {
                last if last <= coverage.start => [Some(problem.add_constraint(total.eq(last))), None],
                f64::INFINITY => [Some(problem.add_constraint(total.geq(coverage.start))), None],
                last => [Some(problem.add_constraint(total.clone().geq(coverage.start))), Some(problem.add_constraint(total.leq(last)))],
            }
        })
        .collect::<Vec<_>>();
    let limits = resources
        .iter()
        .flat_map(|resource| izip!(resource.demands.column_iter(), permitted.column_iter(), shares.column_iter(), &resource.capacities))
        .map(|(demands, permitted, shares, &capacity)| capacity.is_finite().then(|| problem.add_constraint(weighted(izip!(demands, permitted, shares)).into_expression().leq(capacity))))
        .collect::<Vec<_>>();
    let rows = constraints.into_iter().map(|constraint| problem.add_constraint(constraint)).collect::<Vec<_>>();
    let mut solution = problem.solve().map_err(OptimizeError::from)?;
    let status = solution.status();
    Ok(Allocation {
        shares: shares.map(|share| solution.value(share)),
        objective: solution.eval(&objective),
        status,
        duals: (!integer && matches!(status, SolutionStatus::Optimal)).then(|| {
            let dual = solution.compute_dual();
            Duals {
                capacities: DMatrix::from_row_iterator(resources.len(), sites, limits.into_iter().map(|limit| limit.map_or_default(|row| dual.dual(row)))),
                coverage: DVector::from_iterator(items, bounds.into_iter().map(|item_bounds| item_bounds.into_iter().flatten().map(|row| dual.dual(row)).sum())),
                constraints: rows.into_iter().map(|row| dual.dual(row)).collect(),
            }
        }),
        variables: added.into_iter().map(|added| solution.value(added)).collect(),
    })
}
