#![feature(array_try_map, default_field_values, deref_patterns, iter_order_by)]

use nonempty_collections::NEVec;
use rasm_proximity::ProximityError;
use rasm_stats::OpenUnitIntervalError;
use typed_floats::InvalidNumber;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
enum Failure {
    Proximity(ProximityError),
    #[display("proximity failed with {_0:?}")]
    Many(#[error(not(source))] NEVec<ProximityError>),
    Float(InvalidNumber),
    Unit(OpenUnitIntervalError),
    Mesh(parry3d_f64::shape::TriMeshBuilderError),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static core::panic::Location<'static>),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod assembly;
mod points;
mod queries;
mod rays;
mod registration;
