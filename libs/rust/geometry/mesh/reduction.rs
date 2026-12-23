use std::collections::{HashMap, HashSet};
use std::io::Cursor;

use itertools::{Either, Itertools as _};
use manifold_rust::cancel::CancelToken;
use meshopt::{SimplifyOptions, SimplifyVertex, VertexDataAdapter};
use nalgebra::Point3;
use parry3d_f64::bounding_volume::Aabb;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use parry3d_f64::utils::HashablePartialEq;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::solid::trimesh;
use crate::{MeshError, Operation, Solid};

// --- [TYPES] ---------------------------------------------------------------------------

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
    pub mut(self) source_vertices: Vec<u32>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Cloud<'points> {
    Plain(&'points [Point3<f64>]),
    Colored { points: &'points [(Point3<f64>, [f32; 3])], color_weight: f32 },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn reduce(reduction: Reduction, lock: impl FnMut(usize) -> SimplifyVertex, mesh: &TriMesh) -> Result<Option<Reduced>, MeshError> {
    let Reduction { target_error, triangles, simplifier } = reduction;
    let indices = mesh.flat_indices();
    let target = triangles.saturating_mul(3).min(indices.len());
    let target_error = target_error.map_or(f64::INFINITY, f64::from);
    let mut result_error = 0.0;

    let (mut simplified, error) = {
        let (normalize, scale) = normalization(mesh.local_aabb());
        let positions = mesh.vertices().iter().copied().map(normalize).collect::<Vec<_>>();
        let vertices = adapter(&positions);
        let locks = Vec::from_fn(positions.len(), lock);
        let target_error = target_error / scale;
        let (indices, extent) = match simplifier {
            Simplifier::Topology(options) =>
                (meshopt::simplify_with_locks(indices, &vertices, &locks, target, target_error.cast::<f32>(), options | SimplifyOptions::ErrorAbsolute, Some(&mut result_error)), 1.0),
            Simplifier::Sloppy => {
                let extent = f64::from(meshopt::simplify_scale(&vertices));
                (meshopt::simplify_sloppy_with_locks(indices, &vertices, &locks, target, (target_error / extent).min(1.0).cast::<f32>(), Some(&mut result_error)), extent)
            }
        };
        (indices, f64::from(result_error) * extent * scale)
    };

    match simplified.as_mut_slice() {
        [] => Ok(None),
        remaining => {
            meshopt::optimize_vertex_cache_in_place(remaining, mesh.vertices().len());
            let mut source_vertices = meshopt::optimize_vertex_fetch(remaining, &(0..mesh.vertices().len().strict_cast::<u32>()).collect::<Vec<_>>());
            source_vertices.shrink_to_fit();
            let vertices = source_vertices.iter().map(|index| mesh.vertices()[index.strict_cast::<usize>()]).collect();
            let reduced = trimesh(vertices, simplified, mesh.flags(), Operation::Reduce)?;
            let source_vertices = match reduced.vertices().len() {
                count if count == source_vertices.len() => source_vertices,
                _ => {
                    let origins = source_vertices.into_iter().rev().map(|index| (HashablePartialEq::new(mesh.vertices()[index.strict_cast::<usize>()]), index)).collect::<HashMap<_, _>>();
                    reduced.vertices().iter().map(|&vertex| origins[&HashablePartialEq::new(vertex)]).collect()
                }
            };

            let mut edges = HashSet::with_capacity(reduced.flat_indices().len());
            let pinched = reduced
                .indices()
                .iter()
                .flat_map(|&[first, second, third]| [[first, second], [second, third], [third, first]])
                .filter(|&edge| !edges.insert(edge))
                .map(|[start, end]| [start.min(end), start.max(end)])
                .sorted_unstable()
                .dedup()
                .collect();
            Ok(Some(Reduced { pinched, mesh: reduced, error, source_vertices }))
        }
    }
}

pub fn simplify(solid: &Solid, tolerance: Option<StrictlyPositiveFinite>, token: Option<&CancelToken>) -> Result<Option<Solid>, MeshError> {
    Solid::checked(Operation::Simplify, solid.0.simplify(tolerance.map_or_default(f64::from)), token)
}

#[must_use]
pub fn reduce_points(cloud: Cloud<'_>, target: usize) -> Vec<u32> {
    let (points, colors, color_weight) = match cloud {
        Cloud::Plain(points) => (Either::Left(points.iter().copied()), None, 0.0),
        Cloud::Colored { points, color_weight } => (Either::Right(points.iter().map(|&(point, _)| point)), Some(points.iter().map(|&(_, color)| color)), color_weight),
    };
    match target.min(points.len()) {
        0 => Vec::new(),
        target => {
            let points = points.map(|point| Vector::from(point.coords));
            let (normalize, _) = normalization(Aabb::from_points(points.clone()));
            let positions = points.map(normalize).collect::<Vec<_>>();
            meshopt::simplify_points(&adapter(&positions), colors.map(Iterator::collect::<Vec<_>>).as_deref(), color_weight, target)
        }
    }
}

fn normalization(bounds: Aabb) -> (impl Fn(Vector) -> [f32; 3], f64) {
    let [min, max] = [&bounds.mins, &bounds.maxs].map(Vector::to_array);
    let origin = Vector::from_array(core::array::from_fn(|axis| min[axis].midpoint(max[axis])));
    let scale = (bounds.maxs - origin).max(origin - bounds.mins).max_element().max(f64::MIN_POSITIVE);
    (move |point| ((point.clamp(bounds.mins, bounds.maxs) - origin) / scale).to_array().map(f64::cast::<f32>), scale)
}

fn adapter(positions: &[[f32; 3]]) -> VertexDataAdapter<'_> {
    VertexDataAdapter { reader: Cursor::new(meshopt::typed_to_bytes(positions)), vertex_count: positions.len(), vertex_stride: size_of::<[f32; 3]>(), position_offset: 0 }
}
