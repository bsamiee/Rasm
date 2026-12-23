use core::panic::Location;

use nonempty_collections::NEVec;
use rasm_dynamic_simulation::DynamicsError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Dynamics(DynamicsError),
    #[display("network or subsystem failures: {_0:?}")]
    Multiple(#[error(not(source))] NEVec<DynamicsError>),
    Solver(diffsol::DiffsolError),

    #[display("empty evaluation grid")]
    EmptyGrid,
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
