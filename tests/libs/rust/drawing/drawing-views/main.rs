#![feature(cmp_minmax, default_field_values, deref_patterns, iterator_try_collect)]

use core::f64::consts::TAU;

use nalgebra::{Affine3, Isometry3, Point2, Translation3};
use nonempty_collections::NEVec;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::{TriMesh, TriMeshBuilderError};
use rasm_drawing::{DeflectionError, LineworkError};
use rasm_drawing_views::ViewsError;
use rasm_mesh::{Extrusion, MeshError, Solid};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-3);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    CancelledError,
    ClippedCap,
    CoincidentStroke,
    ExtrudedBox,
    ExtrudedCylinder,
    ProjectedPoint,
    TransformedSolid,
    VolumeError,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error("multiple views errors: {0:?}")]
    Views(NEVec<ViewsError>),
    #[error(transparent)]
    Mesh(#[from] MeshError),
    #[error(transparent)]
    TriMesh(#[from] TriMeshBuilderError),
    #[error(transparent)]
    Linework(#[from] LineworkError),
    #[error(transparent)]
    Deflection(#[from] DeflectionError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

impl From<NEVec<ViewsError>> for Failure {
    fn from(value: NEVec<ViewsError>) -> Self { Self::Views(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn box_solid(origin: [f64; 3], size: [f64; 3]) -> Result<Solid, Failure> {
    let profile = [Point2::new(0.0, 0.0), Point2::new(size[0], 0.0), Point2::new(size[0], size[1]), Point2::new(0.0, size[1])];
    let solid = Solid::extrude([profile], size[2], Extrusion { .. }, None)?.ok_or(Failure::Missing(Missing::ExtrudedBox))?;
    let moved = rasm_mesh::transform(&solid, &Affine3::from_matrix_unchecked(Isometry3::from_parts(Translation3::from(origin), nalgebra::UnitQuaternion::identity()).to_homogeneous()), None)?
        .ok_or(Failure::Missing(Missing::TransformedSolid))?;
    Ok(moved)
}

fn cylinder_solid(radius: f64, height: f64, segments: usize) -> Result<Solid, Failure> {
    let ring = Vec::from_fn(segments, |idx| {
        let angle = TAU * idx as f64 / segments as f64;
        Point2::new(radius * angle.cos(), radius * angle.sin())
    });
    Solid::extrude([ring], height, Extrusion { .. }, None)?.ok_or(Failure::Missing(Missing::ExtrudedCylinder))
}

fn quad_surface(corners: [[f64; 3]; 4]) -> Result<TriMesh, Failure> {
    let vertices = corners.map(|[px, py, pz]| Vector::new(px, py, pz)).to_vec();
    Ok(TriMesh::new(vertices, vec![[0, 1, 2], [0, 2, 3]])?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod faces;
mod hlr;
mod projections;
mod sections;
mod shadows;
