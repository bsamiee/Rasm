#![feature(default_field_values)]

use nonempty_collections::NEVec;
use rasm_numerical_analysis::{AnalysisError, ExponentError};
use rasm_stats::BoundsError;
use typed_floats::InvalidNumber;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    NearestAtSite,
    InteriorNaturalNeighbor,
    InteriorGradientInterp,
    InteriorBarycentric,
    InteriorGradient,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Analysis(#[from] AnalysisError),
    #[error("multiple analysis errors: {0:?}")]
    Many(NEVec<AnalysisError>),
    #[error(transparent)]
    Bounds(#[from] BoundsError),
    #[error(transparent)]
    Exponent(#[from] ExponentError),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

impl From<NEVec<AnalysisError>> for Failure {
    fn from(value: NEVec<AnalysisError>) -> Self { Self::Many(value) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod quadrature;
mod roots;
mod scattered;
mod splines;
