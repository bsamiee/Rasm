#![feature(default_field_values, float_conversions)]

use rasm_implicit_modeling::ImplicitError;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Implicit(#[from] ImplicitError),
    #[error("missing expected {0}")]
    Missing(&'static str),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod evaluation;
mod lattices;
mod meshing;
