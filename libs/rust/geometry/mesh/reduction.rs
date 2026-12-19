use std::collections::HashSet;
use std::io::Cursor;

use itertools::{Either, Itertools as _};
use manifold_rust::cancel::CancelToken;
use meshopt::{SimplifyOptions, SimplifyVertex, VertexDataAdapter};
use nalgebra::Point3;
use parry3d_f64::bounding_volume::Aabb;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{MeshError, Operation, Solid};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Simplifier {
    Topology(SimplifyOptions),
    Sloppy,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Reduction {
    pub target_error: Option<StrictlyPositiveFinite> = None,
    pub triangles: usize = 0,
    pub simplifier: Simplifier = Simplifier::Topology(SimplifyOptions::empty()),
}

#[derive(Debug, Clone)]
pub struct Reduced {
    pub mut(self) pinched: Vec<[u32; 2]>,
    pub mut(self) mesh: TriMesh,
    pub mut(self) error: f64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Cloud<'points> {
    Plain(&'points [Point3<f64>]),
    Colored { points: &'points [(Point3<f64>, [f32; 3])], color_weight: f32 },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn reduce(reduction: Reduction, lock: impl FnMut(usize) -> SimplifyVertex, mesh: &TriMesh) -> Result<Option<Reduced>, MeshError> {
    let Reduction { target_error, triangles, simplifier } = reduction;
    let indices = mesh.indices().as_flattened();
    let target = triangles.saturating_mul(3).min(indices.len());
    let target_error = target_error.map_or(f32::INFINITY, |bound| bound.get().cast::<f32>());
    let mut result_error = 0.0;
    let (simplified, scale) = {
        let positions = positions(mesh.vertices().iter().copied(), mesh.local_aabb());
        let vertices = adapter(&positions);
        let locks = Vec::from_fn(positions.len(), lock);
        match simplifier {
            Simplifier::Topology(options) => (meshopt::simplify_with_locks(indices, &vertices, &locks, target, target_error, options | SimplifyOptions::ErrorAbsolute, Some(&mut result_error)), 1.0),
            Simplifier::Sloppy => {
                let scale = meshopt::simplify_scale(&vertices);
                (meshopt::simplify_sloppy_with_locks(indices, &vertices, &locks, target, (target_error / scale).min(1.0), Some(&mut result_error)), scale)
            }
        }
    };
    match simplified.as_slice() {
        [] => Ok(None),
        remaining => {
            let mut ordered = meshopt::optimize_vertex_cache(remaining, mesh.vertices().len());
            drop(simplified);
            let mesh = crate::trimesh(meshopt::optimize_vertex_fetch(&mut ordered, mesh.vertices()), ordered, mesh.flags(), Operation::Reduce)?;
            let mut edges = HashSet::new();
            let pinched = mesh
                .indices()
                .iter()
                .flat_map(|&[first, second, third]| [[first, second], [second, third], [third, first]])
                .filter(|&edge| !edges.insert(edge))
                .map(|[start, end]| [start.min(end), start.max(end)])
                .sorted_unstable()
                .dedup()
                .collect();
            Ok(Some(Reduced { pinched, mesh, error: f64::from(result_error * scale) }))
        }
    }
}

pub fn simplify(solid: &Solid, tolerance: Option<StrictlyPositiveFinite>, token: Option<&CancelToken>) -> Result<Option<Solid>, MeshError> {
    Solid::checked(Operation::Simplify, solid.0.simplify(crate::tolerance(tolerance)), token)
}

#[must_use]
pub fn reduce_points(cloud: Cloud<'_>, target: usize) -> Vec<u32> {
    let (points, colors, color_weight) = match cloud {
        Cloud::Plain(points) => (Either::Left(points.iter().copied()), None, 0.0),
        Cloud::Colored { points, color_weight } => (Either::Right(points.iter().map(|&(point, _)| point)), Some(points.iter().map(|&(_, color)| color).collect::<Vec<_>>()), color_weight),
    };
    match points.len() {
        0 => Vec::new(),
        count => {
            let points = points.map(|point| Vector::from(point.coords));
            meshopt::simplify_points(&adapter(&positions(points.clone(), Aabb::from_points(points))), colors.as_deref(), color_weight, target.min(count))
        }
    }
}

fn positions(points: impl Iterator<Item = Vector>, bounds: Aabb) -> Vec<[f32; 3]> {
    let origin = bounds.center();
    points.map(|point| (point - origin).to_array().map(f64::cast::<f32>)).collect()
}

fn adapter(positions: &[[f32; 3]]) -> VertexDataAdapter<'_> {
    VertexDataAdapter { reader: Cursor::new(meshopt::typed_to_bytes(positions)), vertex_count: positions.len(), vertex_stride: size_of::<[f32; 3]>(), position_offset: 0 }
}
