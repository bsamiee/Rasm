#![feature(default_field_values)]

use nonempty_collections::NEVec;
use rasm_drawing::{DashesError, DeflectionError, FamilyError, FontWeightError, LineworkError, MiterLimitError, PositiveLengthError, ResolutionError, SlantError, WidthError};
use typed_floats::InvalidNumber;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Linework(#[from] LineworkError),
    #[error("multiple linework errors: {0:?}")]
    Lineworks(NEVec<LineworkError>),
    #[error(transparent)]
    Sweep(#[from] linesweeper::Error),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error(transparent)]
    Dashes(#[from] DashesError),
    #[error(transparent)]
    Deflection(#[from] DeflectionError),
    #[error(transparent)]
    Family(#[from] FamilyError),
    #[error(transparent)]
    FontWeight(#[from] FontWeightError),
    #[error(transparent)]
    MiterLimit(#[from] MiterLimitError),
    #[error(transparent)]
    PositiveLength(#[from] PositiveLengthError),
    #[error(transparent)]
    Resolution(#[from] ResolutionError),
    #[error(transparent)]
    Slant(#[from] SlantError),
    #[error(transparent)]
    Width(#[from] WidthError),
    #[error("missing expected {0}")]
    Missing(&'static str),
}

impl From<NEVec<LineworkError>> for Failure {
    fn from(value: NEVec<LineworkError>) -> Self { Self::Lineworks(value) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cleanup;
mod hatches;
mod pages;
mod primitives;
mod regions;
mod strokes;
