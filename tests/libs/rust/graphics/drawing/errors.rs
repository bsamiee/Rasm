use core::panic::Location;

use nonempty_collections::NEVec;
use parry3d_f64::shape::TriMeshBuilderError;
use rasm_drawing::hatches::FamilyError;
use rasm_drawing::strokes::DashesError;
use rasm_drawing::views::ViewError;
use rasm_drawing::{DeflectionError, LineworkError};
use rasm_mesh::MeshError;
use typed_floats::InvalidNumber;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Linework(LineworkError),
    #[display("multiple linework errors: {_0:?}")]
    Lineworks(#[error(not(source))] NEVec<LineworkError>),
    #[display("multiple view errors: {_0:?}")]
    Views(#[error(not(source))] NEVec<ViewError>),
    Mesh(MeshError),
    TriMesh(TriMeshBuilderError),
    Sweep(linesweeper::Error),
    Float(InvalidNumber),
    Dashes(DashesError),
    Deflection(DeflectionError),
    Family(FamilyError),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
