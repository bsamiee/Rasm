use nonempty_collections::NEVec;
use rasm_stats::{BoundsError, LevelsError, OpenUnitIntervalError, StatsError, WindowError};
use typed_floats::InvalidNumber;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    Sample,
    NonemptySpace,
    DimensionDiagnostic,
    Quantile,
    Sensitivity,
    Dimension,
    Output,
    Active,
    Inactive,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Stats(#[from] StatsError),
    #[error("multiple statistics errors: {0:?}")]
    Many(NEVec<StatsError>),
    #[error(transparent)]
    Bounds(#[from] BoundsError),
    #[error(transparent)]
    Level(#[from] LevelsError),
    #[error(transparent)]
    Confidence(#[from] OpenUnitIntervalError),
    #[error(transparent)]
    Window(#[from] WindowError),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Sketch(#[from] datasketches::error::Error),
    #[error("missing {0:?}")]
    Missing(Missing),
}

impl From<NEVec<StatsError>> for Failure {
    fn from(value: NEVec<StatsError>) -> Self { Self::Many(value) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod calibration;
mod descriptive;
mod inference;
mod sampling;
mod sensitivity;
mod sketches;
