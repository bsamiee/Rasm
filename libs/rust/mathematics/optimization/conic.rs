use core::{fmt, iter, mem, slice};
use std::borrow::Cow;

use clarabel::algebra::{BlockConcatenate as _, CscMatrix, MatrixConcatenationError, SparseFormatError, TriangularMatrixChecks as _};
use clarabel::get_infinity;
use clarabel::solver::{DataUpdateError, DefaultInfo, DefaultSettings, DefaultSolution, DefaultSolver, IPSolver as _, SolverStatus, SupportedConeT};
use itertools::{EitherOrBoth, Itertools as _};
use nonempty_collections::NEVec;
#[cfg(target_os = "linux")]
use openblas_src as _;
use ordered_float::OrderedFloat;
use validated::Validated;

use crate::{Input, OptimizeError};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Block {
    pub mut(self) cone: SupportedConeT<f64>,
    pub mut(self) matrix: CscMatrix<f64>,
    pub mut(self) b: Vec<f64>,
}

impl Block {
    pub fn new(cone: SupportedConeT<f64>, matrix: CscMatrix<f64>, b: Vec<f64>) -> Result<Self, OptimizeError> {
        sparse_format(&matrix)?;
        let dimension =
            |expected: Option<usize>| expected.is_some_and(|expected| expected == matrix.m && expected == b.len()).ok_or(Refusal::Dimension { rows: matrix.m, constants: b.len(), expected });
        let unbounded = matches!(cone, SupportedConeT::NonnegativeConeT(_) | SupportedConeT::SecondOrderConeT(1) | SupportedConeT::PSDTriangleConeT(1));
        let refusal = try bikeshed Result<(), Refusal> {
            match &cone {
                SupportedConeT::ZeroConeT(order) | SupportedConeT::NonnegativeConeT(order) | SupportedConeT::SecondOrderConeT(order) => dimension(Some(*order)),
                SupportedConeT::ExponentialConeT() => dimension(Some(3)),
                SupportedConeT::PowerConeT(alpha) if 0.0 < *alpha && *alpha < 1.0 => dimension(Some(3)),
                SupportedConeT::GenPowerConeT(alpha, order) if alpha.iter().all(|&power| power > 0.0) && (1.0 - alpha.iter().sum::<f64>()).abs() < f64::EPSILON * alpha.len() as f64 * 0.5 =>
                    dimension(alpha.len().checked_add(*order)),
                SupportedConeT::PSDTriangleConeT(order) => dimension(order.checked_add(1).and_then(|next| order.checked_mul(next)).map(|count| count / 2)),
                SupportedConeT::PowerConeT(_) | SupportedConeT::GenPowerConeT(..) => Err(Refusal::Power),
            }?;
            b.iter().position(|&constant| !(constant.is_finite() || (unbounded && constant == f64::INFINITY))).map(|index| Refusal::Constant { index }).map_or(Ok(()), Err)?;
            matrix.nzval.iter().position(|value| !value.is_finite()).map_or(Ok(()), |index| {
                let (row, column) = matrix.index_to_coord(index);
                Err(Refusal::Coefficient { row, column })
            })?;
        };
        match refusal {
            Ok(()) => Ok(Self { cone, matrix, b }),
            Err(reason) => Err(OptimizeError::Cone { cone, reason }),
        }
    }

    fn column_values(&self, column: usize) -> impl Iterator<Item = f64> {
        column_entries(&self.matrix, column).map(|(row, value)| match self.b[row] {
            f64::INFINITY => 0.0,
            _ => value,
        })
    }
}

#[derive(Debug, Clone)]
pub struct Update {
    pub quadratic: Option<CscMatrix<f64>> = None,
    pub linear: Vec<f64> = Vec::new(),
    pub blocks: Vec<Block> = Vec::new(),
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum Refusal {
    #[error(
        "holds {rows} matrix rows and {constants} constants where its cone takes {}",
        fmt::from_fn(|formatter| match expected {
            Some(expected) => write!(formatter, "{expected}"),
            None => formatter.write_str("more than a usize counts"),
        })
    )]
    Dimension { rows: usize, constants: usize, expected: Option<usize> },
    #[error("holds a power outside its domain")]
    Power,
    #[error("holds constant {index} as NaN or as an infinity outside a nonnegative row")]
    Constant { index: usize },
    #[error("holds non-finite coefficient ({row}, {column})")]
    Coefficient { row: usize, column: usize },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sparse_format(matrix: &CscMatrix<f64>) -> Result<(), SparseFormatError> {
    match matrix.colptr.first() {
        Some(1..) => Err(SparseFormatError::BadColptr),
        _ => matrix.check_format(),
    }
}

fn column_entries(matrix: &CscMatrix<f64>, column: usize) -> impl Iterator<Item = (usize, f64)> {
    let entries = matrix.colptr[column]..matrix.colptr[column + 1];
    iter::zip(&matrix.rowval[entries.clone()], &matrix.nzval[entries]).map(|(&row, &value)| (row, value))
}

pub fn solve<F>(
    settings: DefaultSettings<f64>,
    termination: F,
    quadratic: Option<&CscMatrix<f64>>,
    linear: &[f64],
    blocks: &[Block],
    updates: &[Update],
) -> Result<NEVec<Result<DefaultSolution<f64>, NEVec<OptimizeError>>>, NEVec<OptimizeError>>
where
    F: FnMut(&DefaultInfo<f64>) -> bool + Send + Sync + 'static,
{
    fn triangle(variables: usize, quadratic: &CscMatrix<f64>) -> Result<Cow<'_, CscMatrix<f64>>, NEVec<OptimizeError>> {
        sparse_format(quadratic).map_err(OptimizeError::from)?;
        iter::chain([Input::QuadraticRows.extent(variables, quadratic.m), Input::QuadraticColumns.extent(variables, quadratic.n)], nonfinite(Input::QuadraticValues, &quadratic.nzval))
            .collect::<Validated<(), _>>()
            .ok()?;
        match quadratic {
            upper if upper.is_triu() => Ok(Cow::Borrowed(upper)),
            lower if lower.is_tril() => Ok(Cow::Owned(lower.t().into())),
            full => {
                let transpose: CscMatrix = full.t().into();
                let differing = |pair| match pair {
                    EitherOrBoth::Both((row, value), (_, mirror)) if OrderedFloat(value) != OrderedFloat(mirror) => Some(row),
                    EitherOrBoth::Left((row, value)) if value != 0.0 => Some(row),
                    _ => None,
                };
                let distinct = (0..variables).flat_map(|column| {
                    column_entries(full, column)
                        .merge_join_by(column_entries(&transpose, column), |(left, _), (right, _)| left.cmp(right))
                        .filter_map(differing)
                        .map(move |row| Err(OptimizeError::Quadratic { row, column }))
                });
                (transpose != *full).then(|| distinct.collect::<Validated<(), _>>().ok()).transpose()?;
                Ok(Cow::Owned(full.to_triu()))
            }
        }
    }

    fn nonfinite(input: Input, values: &[f64]) -> impl Iterator<Item = Result<(), OptimizeError>> {
        values.iter().positions(|value| !value.is_finite()).map(move |index| Err(OptimizeError::Entry { input, index }))
    }

    fn block_shape(blocks: &[Block], variables: usize, limit: f64) -> impl Iterator<Item = Result<(), OptimizeError>> {
        blocks.iter().enumerate().flat_map(move |(block, data)| {
            iter::once(Input::Block { block }.extent(variables, data.matrix.n))
                .chain(data.b.iter().positions(move |&value| value.is_finite() && value >= limit).map(move |row| Err(OptimizeError::ConeRange { block, row, limit })))
        })
    }

    fn revise(
        solver: &mut DefaultSolver<f64>,
        update: &Update,
        blocks: &[Block],
        coefficients: &mut Vec<f64>,
        constants: &mut Vec<f64>,
        limit: f64,
        rhs: impl Fn(f64) -> f64,
    ) -> Result<(), NEVec<OptimizeError>> {
        let variables = solver.data.n;
        let replacement = update.quadratic.as_ref().map(|matrix| triangle(variables, matrix)).transpose()?;
        nonfinite(Input::LinearObjective, &update.linear).collect::<Validated<(), _>>().ok()?;
        let revised = (!update.blocks.is_empty()).then_some(update.blocks.as_slice());
        revised
            .map(|revised| {
                blocks
                    .iter()
                    .map(|block| &block.cone)
                    .zip_longest(revised.iter().map(|block| &block.cone))
                    .position(|pair| pair.left() != pair.right())
                    .map_or(Ok(()), |block| Err(NEVec::from(OptimizeError::Cones { block })))?;
                block_shape(revised, variables, limit).collect::<Validated<(), _>>().ok()
            })
            .transpose()?;
        (try bikeshed Result<(), DataUpdateError> {
            (update.linear.is_empty() || update.linear.len() == variables).ok_or(SparseFormatError::IncompatibleDimension)?;
            revised.map(|revised| iter::zip(blocks, revised).try_for_each(|(base, revised)| base.matrix.check_equal_sparsity(&revised.matrix))).transpose()?;
            replacement.as_deref().map(|matrix| solver.update_P(matrix)).transpose()?;
            solver.update_q(&update.linear)?;
            revised
                .map(|revised| {
                    coefficients.clear();
                    coefficients.extend((0..variables).flat_map(|column| revised.iter().flat_map(move |block| block.column_values(column))));
                    constants.clear();
                    constants.extend(revised.iter().flat_map(|block| block.b.iter().copied()).map(rhs));
                    solver.update_A(coefficients)?;
                    solver.update_b(constants)
                })
                .transpose()?;
        })
        .map_err(|error| OptimizeError::Update(error).into())
    }

    let variables = linear.len();
    let infinity = get_infinity();
    let presolve_limit = match updates {
        [] if settings.presolve_enable => f64::EPSILON.mul_add(-10.0, 1.0) * infinity,
        _ => infinity,
    };
    let rhs = |constant: f64| match constant {
        f64::INFINITY => 1.0_f64.min(presolve_limit * 0.5),
        _ => constant,
    };
    let stack = || -> Result<Cow<'_, CscMatrix<f64>>, NEVec<OptimizeError>> {
        block_shape(blocks, variables, presolve_limit).chain(nonfinite(Input::LinearObjective, linear)).collect::<Validated<(), _>>().ok()?;
        match blocks {
            [] => Ok(Cow::Owned(CscMatrix::zeros((0, variables)))),
            [block] => Ok(Cow::Borrowed(&block.matrix)),
            [_, _, ..] => {
                let matrices = blocks.iter().map(|block| &block.matrix).collect::<Vec<_>>();
                let rows = matrices.iter().map(slice::from_ref).collect::<Vec<_>>();
                CscMatrix::hvcat(&rows).map(Cow::Owned).map_err(|MatrixConcatenationError::IncompatibleDimension| OptimizeError::Format(SparseFormatError::IncompatibleDimension).into())
            }
        }
    };
    let cones = blocks.iter().map(|block| block.cone.clone()).collect::<Vec<_>>();
    let settings = match updates {
        [] => DefaultSettings { verbose: false, ..settings },
        [_, ..] => DefaultSettings { verbose: false, presolve_enable: false, input_sparse_dropzeros: false, chordal_decomposition_enable: false, ..settings },
    };
    let (mut solver, mut coefficients, mut constants) = {
        let (quadratic, mut matrix) = quadratic
            .map_or_else(|| Ok(Cow::Owned(CscMatrix::zeros((variables, variables)))), |matrix| triangle(variables, matrix))
            .map_or_else(Validated::Fail, Validated::Good)
            .map2(stack().map_or_else(Validated::Fail, Validated::Good), |quadratic, matrix| (quadratic, matrix))
            .ok()?;
        let mut constants = blocks.iter().flat_map(|block| block.b.iter().copied()).collect::<Vec<_>>();
        constants.contains(&f64::INFINITY).then(|| {
            let matrix = matrix.to_mut();
            iter::zip(&matrix.rowval, &mut matrix.nzval).filter(|&(&row, _)| constants[row] == f64::INFINITY).for_each(|(_, value)| *value = 0.0);
        });
        constants.iter_mut().for_each(|constant| *constant = rhs(*constant));
        let solver = DefaultSolver::new(&quadratic, linear, &matrix, &constants, &cones, settings).map_err(OptimizeError::from)?;
        let coefficients = match matrix {
            Cow::Borrowed(_) => Vec::new(),
            Cow::Owned(matrix) => matrix.nzval,
        };
        (solver, coefficients, constants)
    };
    let rows = constants.len();
    solver.set_termination_callback(termination);
    let mut outcome = |update: Option<&Update>, remaining: usize| -> Result<DefaultSolution<f64>, NEVec<OptimizeError>> {
        update.map(|update| revise(&mut solver, update, blocks, &mut coefficients, &mut constants, presolve_limit, rhs)).transpose()?;
        solver.solve();
        let next = match remaining {
            0 => DefaultSolution::new(0, 0),
            _ => DefaultSolution::new(variables, rows),
        };
        let solution = mem::replace(&mut solver.solution, next);
        match solution.status {
            SolverStatus::Solved | SolverStatus::AlmostSolved => Ok(solution),
            _ => Err(OptimizeError::Conic { solution }.into()),
        }
    };
    Ok(NEVec::from((outcome(None, updates.len()), iter::zip(updates, (0..updates.len()).rev()).map(|(update, remaining)| outcome(Some(update), remaining)).collect())))
}
