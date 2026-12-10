#![feature(default_field_values)]

use nonempty_collections::NEVec;
use rasm_form_finding::FormError;
use rasm_stats::BoundsError;
use typed_floats::InvalidNumber;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error("form finding failed with {0:?}")]
    Form(NEVec<FormError>),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error(transparent)]
    Bounds(#[from] BoundsError),
    #[error("missing expected {0}")]
    Missing(&'static str),
}

impl From<NEVec<FormError>> for Failure {
    fn from(value: NEVec<FormError>) -> Self { Self::Form(value) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod fdm;
mod inverse;
mod relaxation;
mod validation;
