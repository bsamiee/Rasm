use core::panic::Location;

use parry3d_f64::shape::TriMeshBuilderError;
use rasm_mesh::{MeshError, TaperError};
use typed_floats::InvalidNumber;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Mesh(MeshError),
    TriMesh(TriMeshBuilderError),
    Float(InvalidNumber),
    Taper(TaperError),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
