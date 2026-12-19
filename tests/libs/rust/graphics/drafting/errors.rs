use core::panic::Location;

use nonempty_collections::NEVec;
use rasm_drafting::notation::{DenominatorError, IncrementError};
use rasm_drafting::terminators::IncludedAngleError;
use rasm_drafting::{DraftingError, Graphics};
use rasm_drawing::{LineworkError, PositiveLengthError, ResolutionError};
use ttf_parser::FaceParsingError;
use typed_floats::InvalidNumber;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Drafting(DraftingError),
    #[display("multiple drafting errors: {_0:?}")]
    Draftings(#[error(not(source))] NEVec<DraftingError>),
    Linework(LineworkError),
    #[display("multiple linework errors: {_0:?}")]
    Lineworks(#[error(not(source))] NEVec<LineworkError>),
    Sweep(linesweeper::Error),
    Float(InvalidNumber),
    FontFace(FaceParsingError),
    PositiveLength(PositiveLengthError),
    Resolution(ResolutionError),
    IncludedAngle(IncludedAngleError),
    Increment(IncrementError),
    Denominator(DenominatorError),
    #[display("expected one annotation graphic, found {_0:?}")]
    Graphics(#[error(not(source))] Vec<Graphics>),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
