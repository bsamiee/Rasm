use nonempty_collections::NEVec;
use rasm_form_finding::FormError;
use rasm_stats::BoundsError;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    #[display("form finding failed with {_0:?}")]
    Form(#[error(not(source))] NEVec<FormError>),
    Bounds(BoundsError),
    #[display("expected {expected} optima, found {found}")]
    Optima {
        expected: usize,
        found: usize,
    },
}
