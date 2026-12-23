use core::panic::Location;

use rasm_implicit_modeling::ImplicitError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Implicit(ImplicitError),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
