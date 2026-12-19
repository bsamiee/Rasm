#![feature(default_field_values, float_conversions, integer_casts, mut_restriction, vec_into_chunks)]

use manifold_rust::types::Error;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::{TriMesh, TriMeshBuilderError, TriMeshFlags};
use typed_floats::tf64::StrictlyPositiveFinite;

pub mod csg;
pub mod measures;
pub mod reduction;
pub mod refinement;
pub mod sections;
mod solid;

pub use solid::{Extrusion, Import, Solid, Source, Taper, TaperError};

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Operation {
    Import,
    Extrude,
    Revolve,
    Transform,
    Warp,
    Boolean,
    Hull,
    Minkowski,
    Trim,
    Refine,
    Simplify,
    Export,
    Reduce,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "kebab-case")]
pub enum Defect {
    SelfIntersecting,
    Inverted,
}

#[derive(Debug, thiserror::Error)]
pub enum MeshError {
    #[error("cannot complete {operation}: {status}")]
    Kernel { operation: Operation, status: Error },
    #[error("{operation} produced a surface that is {defect}")]
    Invalid { operation: Operation, defect: Defect },
    #[error("{operation} built no triangle mesh")]
    Mesh { operation: Operation, source: TriMeshBuilderError },
}

fn tolerance(tolerance: Option<StrictlyPositiveFinite>) -> f64 { tolerance.map_or_default(f64::from) }

fn trimesh(vertices: Vec<Vector>, indices: Vec<u32>, flags: TriMeshFlags, operation: Operation) -> Result<TriMesh, MeshError> {
    TriMesh::new(vertices, indices.into_chunks::<3>())
        .and_then(|mut mesh| mesh.set_flags(flags).map_err(TriMeshBuilderError::TopologyError).map(|()| mesh))
        .map_err(|source| MeshError::Mesh { operation, source })
}
