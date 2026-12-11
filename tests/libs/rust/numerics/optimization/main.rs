#![feature(default_field_values)]

use nonempty_collections::NEVec;
use rasm_optimization::OptimizeError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    LpShadowPrices,
    FeasibleAssignments,
    ModelDualPrices,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Optimize(#[from] OptimizeError),
    #[error("optimization failures: {0:?}")]
    Many(NEVec<OptimizeError>),
    #[error(transparent)]
    Bounds(#[from] rasm_stats::BoundsError),
    #[error(transparent)]
    Coverage(#[from] rasm_optimization::CoverageError),
    #[error(transparent)]
    Float(#[from] typed_floats::InvalidNumber),
    #[error("expected {0:?}")]
    Missing(Missing),
    #[error("unexpected optimizer outcome {0:?}")]
    Nonlinear(itertools::Either<!, NEVec<OptimizeError>>),
}

impl From<NEVec<OptimizeError>> for Failure {
    fn from(value: NEVec<OptimizeError>) -> Self { Self::Many(value) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod conic;
mod linear;
mod nonlinear;
mod pareto;
