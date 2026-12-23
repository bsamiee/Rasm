use core::panic::Location;

use rasm_planar_geometry::PlanarError;
use typed_floats::InvalidNumber;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Planar(PlanarError),
    Float(InvalidNumber),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
