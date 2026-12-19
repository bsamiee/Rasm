use core::iter;
use core::ops::ControlFlow;
use core::range::RangeInclusive;

use fidget::mesh::{Mesh, Octree, Settings};
use fidget::shape::ShapeTracingEval;
use nalgebra::{Matrix4, Vector3, Vector4};
use parry3d_f64::math::Vector;
use parry3d_f64::shape::{TriMesh, TriMeshBuilderError};

use crate::domain::{Classification, subdivide};
use crate::projection::newton_displacement;
use crate::sampling::Sampler;
use crate::{Domain, Evaluation, ImplicitError, Shape};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Boundary {
    Open,
    Capped,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Surface {
    pub mesh: TriMesh,
    pub gradients: Vec<Vector3<f64>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn mesh(shape: &Shape, evaluation: &Evaluation<'_>, size: f64, boundary: Boundary, domain: Domain) -> Result<Option<Surface>, ImplicitError> {
    let depth = domain.depth(size)?;
    let (half, octree) = match boundary {
        Boundary::Open => (None, domain.half),
        Boundary::Capped => (Some(domain.half), Vector3::repeat(domain.half.max())),
    };
    let vars = shape.bind(evaluation, domain.center, half);
    let mut evaluator = ShapeTracingEval::default();
    subdivide(evaluation, depth, RangeInclusive { start: -octree, last: octree }, (), &mut |(), cell, remaining| {
        let enclosure = shape.interval(&mut evaluator, &vars, cell)?;
        match Classification::from(enclosure) {
            Classification::Straddling if !(enclosure.lower().is_finite() && enclosure.upper().is_finite()) =>
                remaining.map_or_else(|| Err(ImplicitError::Singular { cell: domain.world(cell) }), |_| Ok(ControlFlow::Continue(()))),
            Classification::Inside | Classification::Outside | Classification::Straddling => Ok(ControlFlow::Break(())),
        }
    })?;
    let settings = Settings { depth, world_to_model: Matrix4::new_nonuniform_scaling(&octree), threads: evaluation.threads, cancel: evaluation.cancel.clone().unwrap_or_default() };
    let Mesh { triangles, mut vertices } = Octree::build(&shape.jit.bind(&vars)?, &settings).ok_or(ImplicitError::Cancelled)?.walk_dual();
    let mut corners = vec![Vector4::zeros(); vertices.len()];
    triangles.iter().for_each(|triangle| corners[triangle.z] += vertices[triangle.x].push(1.0));
    let centroids = corners.into_iter().enumerate().filter(|(_, sum)| sum.w > 0.0).map(|(index, sum)| (index, sum.xyz() / sum.w)).collect::<Vec<_>>();
    let mut sampler = Sampler::<(f64, Vector3<f64>)>::new(shape, evaluation, &vars);
    let settled = sampler.evaluate(centroids.iter().map(|&(_, centroid)| centroid))?;
    iter::zip(centroids, settled).for_each(|((index, centroid), &(value, gradient))| {
        newton_displacement(value, gradient).into_iter().for_each(|step| vertices[index] = (centroid.cast::<f64>() - step).cast::<f32>());
    });
    let indices = triangles
        .into_iter()
        .map(|triangle| <[usize; 3]>::from(triangle).try_map(u32::try_from))
        .collect::<Result<Vec<_>, _>>()
        .map_err(|source| ImplicitError::Capacity { vertices: vertices.len(), source })?;
    let gradients = sampler.evaluate(vertices.iter().copied())?;
    match TriMesh::new(vertices.into_iter().map(|vertex| Vector::from((domain.center + vertex.cast::<f64>()).coords)).collect(), indices) {
        Ok(mesh) => Ok(Some(Surface { mesh, gradients: gradients.iter().map(|&(_, gradient)| gradient).collect() })),
        Err(TriMeshBuilderError::EmptyIndices) => Ok(None),
        Err(source) => Err(ImplicitError::from(source)),
    }
}
