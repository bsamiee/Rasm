#[cfg(feature = "conic")]
use clarabel::{
    algebra::SparseFormatError,
    solver::{DataUpdateError, DefaultSolution, SolverError, SupportedConeT},
};
#[cfg(feature = "linear")]
use good_lp::{ResolutionError, solvers::MipGapError};
#[cfg(feature = "nonlinear")]
use nalgebra::DVector;
#[cfg(feature = "nonlinear")]
use nlopt::{Algorithm, FailState};
use nonempty_collections::NEVec;

#[cfg(feature = "conic")]
use crate::conic::Refusal;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[non_exhaustive]
pub enum Input {
    #[cfg(feature = "nonlinear")]
    #[display("start")]
    Start,
    #[cfg(feature = "nonlinear")]
    #[display("bounds")]
    Bounds,
    #[cfg(feature = "nonlinear")]
    #[display("initial step")]
    InitialStep,
    #[cfg(feature = "nonlinear")]
    #[display("xtol_abs")]
    XtolAbs,
    #[cfg(feature = "nonlinear")]
    #[display("local xtol_abs")]
    LocalXtolAbs,
    #[cfg(feature = "linear")]
    #[display("demand rows of resource {resource}")]
    DemandRows { resource: usize },
    #[cfg(feature = "linear")]
    #[display("demand columns of resource {resource}")]
    DemandColumns { resource: usize },
    #[cfg(feature = "linear")]
    #[display("capacities of resource {resource}")]
    Capacities { resource: usize },
    #[display("constraint columns")]
    Constraints,
    #[cfg(feature = "conic")]
    #[display("quadratic rows")]
    QuadraticRows,
    #[cfg(feature = "conic")]
    #[display("quadratic columns")]
    QuadraticColumns,
    #[cfg(feature = "conic")]
    #[display("quadratic coefficients")]
    QuadraticValues,
    #[cfg(feature = "conic")]
    #[display("linear objective")]
    LinearObjective,
    #[cfg(feature = "conic")]
    #[display("columns of block {block}")]
    Block { block: usize },
}

impl Input {
    pub(super) fn extent(self, expected: usize, found: usize) -> Result<(), OptimizeError> { (expected == found).ok_or(OptimizeError::Shape { input: self, expected, found }) }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum OptimizeError {
    #[error("{input} holds {found} entries where the problem holds {expected}")]
    Shape { input: Input, expected: usize, found: usize },
    #[error("{input} entry {index} lies outside its domain")]
    Entry { input: Input, index: usize },
    #[cfg(feature = "nonlinear")]
    #[error("a nonlinear problem needs 1 through {} variables, found {count}", u32::MAX)]
    Variables { count: usize },
    #[cfg(feature = "linear")]
    #[error("item {item} holds no share a finite cost and demand permit")]
    Item { item: usize },
    #[cfg(feature = "conic")]
    #[error("{cone} block {reason}")]
    Cone { cone: SupportedConeT<f64>, reason: Refusal },
    #[cfg(feature = "conic")]
    #[error("quadratic entry ({row}, {column}) differs from its mirrored entry")]
    Quadratic { row: usize, column: usize },
    #[cfg(feature = "conic")]
    #[error("block {block} constant {row} reaches the solver infinity bound {limit}")]
    ConeRange { block: usize, row: usize, limit: f64 },
    #[cfg(feature = "conic")]
    #[error("update cones differ from the base cones at block {block}")]
    Cones { block: usize },
    #[cfg(feature = "conic")]
    #[error(transparent)]
    Format(#[from] SparseFormatError),
    #[cfg(feature = "conic")]
    #[error(transparent)]
    Solver(#[from] SolverError),
    #[cfg(feature = "conic")]
    #[error(transparent)]
    Update(#[from] DataUpdateError),
    #[cfg(feature = "conic")]
    #[error("conic solve ended {}", solution.status)]
    Conic { solution: DefaultSolution<f64> },
    #[cfg(feature = "linear")]
    #[error(transparent)]
    Gap(#[from] MipGapError),
    #[cfg(feature = "linear")]
    #[error(transparent)]
    Resolution(#[from] ResolutionError),
    #[cfg(feature = "nonlinear")]
    #[error("nlopt refused {algorithm:?} with {state:?}")]
    Algorithm { algorithm: Algorithm, state: FailState },
    #[cfg(feature = "nonlinear")]
    #[error("nlopt refused constraint {constraint} with {state:?}")]
    Constraint { constraint: usize, state: FailState },
    #[cfg(feature = "nonlinear")]
    #[error("constraint {constraint} row {row} returned {value} outside tolerance {tolerance}")]
    ConstraintViolation { constraint: usize, row: usize, value: f64, tolerance: f64 },
    #[cfg(feature = "nonlinear")]
    #[error("nonlinear solve ended at objective {objective} with status {termination:?}")]
    Nonlinear { point: DVector<f64>, objective: f64, termination: Option<FailState> },
}

impl From<OptimizeError> for NEVec<OptimizeError> {
    fn from(value: OptimizeError) -> Self { Self::new(value) }
}
