use core::num::TryFromIntError;
use core::range::RangeInclusive;

use fidget::shape::{MissingVar, ShapeBulkEvalError, ShapeTracingEvalError};
use fidget_core::eval::BulkEvalError;
use nalgebra::Point3;
use parry3d_f64::shape::TriMeshBuilderError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum ImplicitError {
    #[error(transparent)]
    Evaluation(#[from] ShapeBulkEvalError),
    #[error(transparent)]
    Bulk(#[from] BulkEvalError),
    #[error("field not finite at point {index}")]
    NotFinite { index: usize },
    #[error("field singular in cell from {} through {}", .cell.start, .cell.last)]
    Singular { cell: RangeInclusive<Point3<f64>> },
    #[error("cell size {size} resolves no octree over half extent {extent}")]
    Resolution { size: f64, extent: f32 },
    #[error("evaluation cancelled")]
    Cancelled,

    #[error("{vertices} vertices exceed u32 triangle mesh indices")]
    Capacity { vertices: usize, source: TryFromIntError },
    #[error(transparent)]
    Mesh(#[from] TriMeshBuilderError),
}

impl From<MissingVar> for ImplicitError {
    fn from(value: MissingVar) -> Self { Self::Evaluation(value.into()) }
}

impl From<ShapeTracingEvalError> for ImplicitError {
    fn from(ShapeTracingEvalError::MissingVar(source): ShapeTracingEvalError) -> Self { source.into() }
}
