#![feature(default_field_values)]

use nonempty_collections::NEVec;
use rasm_proximity::ProximityError;
use rasm_stats::OpenUnitIntervalError;
use typed_floats::InvalidNumber;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Proximity(#[from] ProximityError),
    #[error("proximity failed with {0:?}")]
    Many(NEVec<ProximityError>),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error(transparent)]
    Unit(#[from] OpenUnitIntervalError),
    #[error(transparent)]
    Mesh(#[from] parry3d_f64::shape::TriMeshBuilderError),
    #[error("missing expected {0}")]
    Missing(&'static str),
}

impl From<NEVec<ProximityError>> for Failure {
    fn from(value: NEVec<ProximityError>) -> Self { Self::Many(value) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod assembly;
mod points;
mod queries;
mod rays;
mod registration;
