use nonempty_collections::NEVec;
use rasm_stats::sampling::WindowError;
use rasm_stats::sensitivity::LevelsError;
use rasm_stats::{BoundsError, OpenUnitIntervalError, StatsError};

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Stats(StatsError),
    #[display("multiple statistics errors: {_0:?}")]
    Many(#[error(not(source))] NEVec<StatsError>),
    Bounds(BoundsError),
    Level(LevelsError),
    Confidence(OpenUnitIntervalError),
    Window(WindowError),
    Json(serde_json::Error),
    Sketch(datasketches::error::Error),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static core::panic::Location<'static>),
}
